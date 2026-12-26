-- DOKANTO: guest checkout with explicit fulfillment choice.
-- Prepared for review only. Do not apply to production until reviewed and tested.

CREATE OR REPLACE FUNCTION public.create_guest_order_v5(p_store_id uuid, p_customer_name text, p_customer_phone text, p_shipping_address text, p_fulfillment_method text, p_items jsonb, p_discount_code text, p_request_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
DECLARE
  v_store_active boolean;
  v_accepts_pickup boolean;
  v_item record;
  v_product record;
  v_discount record;
  v_order_id uuid;
  v_tracking_token uuid;
  v_unit_price numeric;
  v_subtotal numeric := 0;
  v_discount_amount numeric := 0;
  v_final_amount numeric;
  v_request_payload jsonb;
BEGIN
  IF p_request_id IS NULL THEN
    RAISE EXCEPTION 'شناسه درخواست الزامی است';
  END IF;

  IF p_store_id IS NULL
     OR length(trim(coalesce(p_customer_name, ''))) < 2
     OR length(trim(coalesce(p_customer_phone, ''))) < 5
     OR p_fulfillment_method IS NULL
     OR p_fulfillment_method NOT IN ('delivery','store_pickup')
     OR (p_fulfillment_method = 'delivery' AND length(trim(coalesce(p_shipping_address, ''))) < 5) THEN
    RAISE EXCEPTION 'اطلاعات مشتری کامل نیست';
  END IF;

  IF p_items IS NULL
     OR jsonb_typeof(p_items) IS DISTINCT FROM 'array'
     OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'سبد خرید نامعتبر یا خالی است';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_items) AS e(value)
    WHERE jsonb_typeof(e.value) IS DISTINCT FROM 'object'
       OR coalesce(e.value->>'product_id', '') !~
       '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
       OR coalesce(e.value->>'quantity', '') !~ '^[1-9][0-9]*$'
       OR (e.value->>'quantity')::numeric > 2147483647
  ) THEN
    RAISE EXCEPTION 'شناسه کالا یا تعداد نامعتبر است';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_items) AS e(value)
    GROUP BY (e.value->>'product_id')::uuid
    HAVING sum((e.value->>'quantity')::bigint) > 2147483647
  ) THEN
    RAISE EXCEPTION 'تعداد کالا بیش از حد مجاز است';
  END IF;

  SELECT is_active, accepts_store_pickup
  INTO v_store_active, v_accepts_pickup
  FROM public.stores
  WHERE id = p_store_id;

  IF NOT FOUND OR v_store_active IS NOT TRUE THEN
    RAISE EXCEPTION 'فروشگاه فعال نیست';
  END IF;

  IF p_fulfillment_method = 'store_pickup' AND v_accepts_pickup IS NOT TRUE THEN
    RAISE EXCEPTION 'تحویل حضوری در این فروشگاه فعال نیست';
  END IF;

  SELECT jsonb_build_object(
    'store_id', p_store_id,
    'customer_name', trim(p_customer_name),
    'customer_phone', trim(p_customer_phone),
    'shipping_address', coalesce(trim(p_shipping_address), ''),
    'fulfillment_method', p_fulfillment_method,
    'discount_code',
      nullif(trim(coalesce(p_discount_code, '')), ''),
    'items',
      jsonb_agg(
        jsonb_build_object(
          'product_id', q.product_id,
          'quantity', q.quantity
        )
        ORDER BY q.product_id
      )
  )
  INTO v_request_payload
  FROM (
    SELECT
      (e.value->>'product_id')::uuid AS product_id,
      sum((e.value->>'quantity')::bigint) AS quantity
    FROM jsonb_array_elements(p_items) AS e(value)
    GROUP BY (e.value->>'product_id')::uuid
  ) AS q;

  INSERT INTO public.orders (
    store_id,
    customer_name,
    customer_phone,
    shipping_address,
    fulfillment_method,
    total_amount,
    discount_amount,
    final_amount,
    idempotency_key,
    request_payload
  )
  VALUES (
    p_store_id,
    trim(p_customer_name),
    trim(p_customer_phone),
    coalesce(trim(p_shipping_address), ''),
    p_fulfillment_method,
    0, 0, 0,
    p_request_id,
    v_request_payload
  )
  ON CONFLICT (store_id, idempotency_key)
  DO NOTHING
  RETURNING id, tracking_token
  INTO v_order_id, v_tracking_token;

  IF NOT FOUND THEN
    SELECT id, tracking_token, request_payload
    INTO v_order_id, v_tracking_token, v_request_payload
    FROM public.orders
    WHERE store_id = p_store_id
      AND idempotency_key = p_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'بررسی درخواست تکراری ناموفق بود';
    END IF;

    IF v_request_payload IS DISTINCT FROM (
      SELECT jsonb_build_object(
        'store_id', p_store_id,
        'customer_name', trim(p_customer_name),
        'customer_phone', trim(p_customer_phone),
        'shipping_address', coalesce(trim(p_shipping_address), ''),
        'fulfillment_method', p_fulfillment_method,
        'discount_code',
          nullif(trim(coalesce(p_discount_code, '')), ''),
        'items',
          jsonb_agg(
            jsonb_build_object(
              'product_id', q.product_id,
              'quantity', q.quantity
            )
            ORDER BY q.product_id
          )
      )
      FROM (
        SELECT
          (e.value->>'product_id')::uuid AS product_id,
          sum((e.value->>'quantity')::bigint) AS quantity
        FROM jsonb_array_elements(p_items) AS e(value)
        GROUP BY (e.value->>'product_id')::uuid
      ) AS q
    ) THEN
      RAISE EXCEPTION 'شناسه درخواست قبلاً با اطلاعات دیگری استفاده شده است';
    END IF;

    RETURN v_tracking_token;
  END IF;

  FOR v_item IN
    SELECT
      (e.value->>'product_id')::uuid AS product_id,
      sum((e.value->>'quantity')::bigint) AS quantity
    FROM jsonb_array_elements(p_items) AS e(value)
    GROUP BY (e.value->>'product_id')::uuid
    ORDER BY (e.value->>'product_id')::uuid
  LOOP
    SELECT id, name, price, discount_price,
           discount_percent, stock, is_active
    INTO v_product
    FROM public.products
    WHERE id = v_item.product_id
      AND store_id = p_store_id
    FOR UPDATE;

    IF NOT FOUND OR v_product.is_active IS NOT TRUE THEN
      RAISE EXCEPTION 'یکی از کالاها موجود یا فعال نیست';
    END IF;

    IF v_product.stock < v_item.quantity THEN
      RAISE EXCEPTION 'موجودی کالا کافی نیست: %', v_product.name;
    END IF;

    IF v_product.price <= 0 THEN
      RAISE EXCEPTION 'قیمت کالا نامعتبر است';
    END IF;

    IF v_product.discount_price > 0
       AND v_product.discount_price < v_product.price THEN
      v_unit_price := v_product.discount_price;
    ELSIF v_product.discount_percent > 0
       AND v_product.discount_percent <= 100 THEN
      v_unit_price := round(
        v_product.price *
        (1 - v_product.discount_percent / 100), 2
      );
    ELSE
      v_unit_price := v_product.price;
    END IF;

    IF v_unit_price <= 0 THEN
      RAISE EXCEPTION 'قیمت نهایی کالا نامعتبر است';
    END IF;

    v_subtotal := v_subtotal +
                  (v_unit_price * v_item.quantity);

    UPDATE public.products
    SET stock = stock - v_item.quantity::integer
    WHERE id = v_item.product_id;

    INSERT INTO public.order_items (
      order_id, product_id, product_name,
      quantity, unit_price, total_price
    )
    VALUES (
      v_order_id, v_item.product_id, v_product.name,
      v_item.quantity::integer, v_unit_price,
      v_unit_price * v_item.quantity
    );
  END LOOP;

  IF nullif(trim(coalesce(p_discount_code, '')), '') IS NOT NULL THEN

    SELECT *
    INTO v_discount
    FROM public.discount_codes
    WHERE store_id = p_store_id
      AND upper(code) = upper(trim(p_discount_code))
    FOR UPDATE;

    IF NOT FOUND OR v_discount.is_active IS NOT TRUE THEN
      RAISE EXCEPTION 'کد تخفیف نامعتبر یا غیرفعال است';
    END IF;

    IF v_discount.starts_at IS NOT NULL
       AND now() < v_discount.starts_at THEN
      RAISE EXCEPTION 'زمان استفاده از کد تخفیف نرسیده است';
    END IF;

    IF v_discount.expires_at IS NOT NULL
       AND now() > v_discount.expires_at THEN
      RAISE EXCEPTION 'کد تخفیف منقضی شده است';
    END IF;

    IF v_discount.usage_limit IS NOT NULL
       AND v_discount.usage_count >= v_discount.usage_limit THEN
      RAISE EXCEPTION 'ظرفیت کد تخفیف تمام شده است';
    END IF;

    IF v_discount.min_order_amount < 0
       OR v_subtotal < v_discount.min_order_amount
       OR v_discount.discount_value <= 0 THEN
      RAISE EXCEPTION 'شرایط استفاده از کد تخفیف برقرار نیست';
    END IF;

    IF v_discount.discount_type = 'percent' THEN
      IF v_discount.discount_value > 100 THEN
        RAISE EXCEPTION 'درصد تخفیف نامعتبر است';
      END IF;

      v_discount_amount :=
        v_subtotal * v_discount.discount_value / 100;

    ELSIF v_discount.discount_type = 'fixed' THEN
      v_discount_amount := v_discount.discount_value;

    ELSE
      RAISE EXCEPTION 'نوع کد تخفیف نامعتبر است';
    END IF;

    IF v_discount.max_discount_amount IS NOT NULL THEN
      IF v_discount.max_discount_amount < 0 THEN
        RAISE EXCEPTION 'سقف تخفیف نامعتبر است';
      END IF;

      v_discount_amount := least(
        v_discount_amount,
        v_discount.max_discount_amount
      );
    END IF;

    v_discount_amount := least(
      round(v_discount_amount, 2),
      v_subtotal
    );

    UPDATE public.discount_codes
    SET usage_count = usage_count + 1
    WHERE id = v_discount.id;
  END IF;

  v_final_amount := v_subtotal - v_discount_amount;

  UPDATE public.orders
  SET total_amount = v_subtotal,
      discount_amount = v_discount_amount,
      final_amount = v_final_amount,
      discount_code =
        nullif(trim(coalesce(p_discount_code, '')), ''),
      fulfillment_method = p_fulfillment_method,
      updated_at = now()
  WHERE id = v_order_id;

  RETURN v_tracking_token;
END;
$function$
;

CREATE OR REPLACE FUNCTION public.get_guest_order_status_v2(p_tracking_token uuid)
RETURNS TABLE(
  customer_name text,
  total_amount numeric,
  discount_amount numeric,
  final_amount numeric,
  payment_status text,
  order_status text,
  created_at timestamptz,
  fulfillment_method text
)
LANGUAGE sql
SECURITY DEFINER
SET search_path TO 'pg_catalog'
AS $function$
  SELECT o.customer_name, o.total_amount, o.discount_amount,
         o.final_amount, o.payment_status, o.order_status,
         o.created_at, o.fulfillment_method
  FROM public.orders AS o
  WHERE o.tracking_token = p_tracking_token
  LIMIT 1;
$function$;

GRANT EXECUTE ON FUNCTION public.create_guest_order_v5(uuid,text,text,text,text,jsonb,text,uuid) TO anon;
GRANT EXECUTE ON FUNCTION public.get_guest_order_status_v2(uuid) TO anon;

COMMENT ON FUNCTION public.create_guest_order_v5(uuid,text,text,text,text,jsonb,text,uuid)
IS 'Guest checkout with idempotency and delivery/store-pickup validation.';
COMMENT ON FUNCTION public.get_guest_order_status_v2(uuid)
IS 'Guest order status including fulfillment method.';

-- Expose only the store-pickup availability flag needed by the public checkout.
CREATE OR REPLACE VIEW public.public_stores AS
SELECT id, name, description, logo_url, is_active, accepts_store_pickup
FROM public.stores
WHERE is_active = true;

GRANT SELECT ON public.public_stores TO anon;
