-- DOKANTO: consistent lock ordering for cart reservations.
-- Safe to dry-run. This migration does not alter stock values or existing rows.
-- All three paths take the same per-cart/product advisory lock first, then
-- reservation row locks, then product row locks. This also protects absent rows.

CREATE OR REPLACE FUNCTION public.reserve_cart_item(p_cart_id uuid, p_store_id uuid, p_product_id uuid, p_quantity integer)
 RETURNS timestamp with time zone
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_stock integer;
  v_old_quantity integer := 0;
  v_old_store_id uuid;
  v_old_expires_at timestamptz;
  v_product_store_id uuid;
  v_delta integer;
  v_expires timestamptz;
BEGIN
  IF p_cart_id IS NULL OR p_store_id IS NULL OR p_product_id IS NULL
     OR p_quantity IS NULL OR p_quantity < 0 THEN
    RAISE EXCEPTION 'اطلاعات رزرو معتبر نیست';
  END IF;

  -- Serialize the whole cart before the per-product lock. This closes the
  -- phantom-row window when checkout and a second tab modify different items.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('cart:' || p_cart_id::text, 0)
  );

  -- Serialize even when no reservation row exists yet. Row locks alone cannot
  -- protect the absent-row case for concurrent first-time cart requests.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_cart_id::text || ':' || p_product_id::text, 0)
  );

  PERFORM 1 FROM public.stores s
  WHERE s.id = p_store_id AND s.is_active = true;
  IF NOT FOUND THEN RAISE EXCEPTION 'فروشگاه فعال نیست'; END IF;

  /*
   * Keep a consistent lock order: reservation row first, product row second.
   * This matches create_guest_order_v4 and the expiry worker.
   */
  SELECT r.quantity, r.store_id, r.expires_at
  INTO v_old_quantity, v_old_store_id, v_old_expires_at
  FROM public.cart_reservations r
  WHERE r.cart_id = p_cart_id AND r.product_id = p_product_id
  FOR UPDATE;

  IF v_old_store_id IS NOT NULL AND v_old_store_id <> p_store_id THEN
    RAISE EXCEPTION 'رزرو متعلق به این فروشگاه نیست';
  END IF;

  v_old_quantity := coalesce(v_old_quantity, 0);

  -- Lock reservation first, then product. An expired reservation for this
  -- exact cart/product is restored here without running the global sweeper.
  SELECT p.stock, p.store_id INTO v_stock, v_product_store_id
  FROM public.products p
  WHERE p.id = p_product_id
  FOR UPDATE;
  IF NOT FOUND OR v_product_store_id <> p_store_id THEN
    RAISE EXCEPTION 'کالا پیدا نشد یا متعلق به این فروشگاه نیست';
  END IF;

  IF v_old_store_id IS NOT NULL AND v_old_expires_at <= now() THEN
    UPDATE public.products
    SET stock = stock + v_old_quantity
    WHERE id = p_product_id;
    v_stock := v_stock + v_old_quantity;

    DELETE FROM public.cart_reservations
    WHERE cart_id = p_cart_id AND product_id = p_product_id;

    v_old_quantity := 0;
    v_old_store_id := NULL;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.products p
    WHERE p.id = p_product_id AND p.store_id = p_store_id
      AND p.is_active = true
  ) THEN
    RAISE EXCEPTION 'کالا پیدا نشد یا غیرفعال است';
  END IF;

  v_delta := p_quantity - v_old_quantity;

  IF v_delta > v_stock THEN
    RAISE EXCEPTION 'موجودی کالا کافی نیست';
  END IF;

  IF v_delta <> 0 THEN
    UPDATE public.products
    SET stock = stock - v_delta
    WHERE id = p_product_id;
  END IF;

  IF p_quantity = 0 THEN
    DELETE FROM public.cart_reservations
    WHERE cart_id = p_cart_id AND product_id = p_product_id;
    RETURN now();
  END IF;

  v_expires := now() + interval '15 minutes';
  INSERT INTO public.cart_reservations(cart_id, store_id, product_id, quantity, expires_at, updated_at)
  VALUES (p_cart_id, p_store_id, p_product_id, p_quantity, v_expires, now())
  ON CONFLICT (cart_id, product_id)
  DO UPDATE SET store_id = EXCLUDED.store_id,
                quantity = EXCLUDED.quantity,
                expires_at = EXCLUDED.expires_at,
                updated_at = now();
  RETURN v_expires;
END;
$function$
;

CREATE OR REPLACE FUNCTION public.create_guest_order_v4(p_cart_id uuid, p_store_id uuid, p_customer_name text, p_customer_phone text, p_shipping_address text, p_items jsonb, p_discount_code text, p_request_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
DECLARE
  v_store_active boolean;
  v_item record;
  v_reservation record;
  v_product record;
  v_discount record;
  v_order_id uuid;
  v_tracking_token uuid;
  v_unit_price numeric;
  v_subtotal numeric := 0;
  v_discount_amount numeric := 0;
  v_final_amount numeric;
  v_request_payload jsonb;
  v_lock_product_id uuid;
BEGIN
  IF p_request_id IS NULL THEN
    RAISE EXCEPTION 'شناسه درخواست الزامی است';
  END IF;

  IF p_cart_id IS NULL OR p_store_id IS NULL
     OR length(trim(coalesce(p_customer_name, ''))) < 2
     OR length(trim(coalesce(p_customer_phone, ''))) < 5
     OR length(trim(coalesce(p_shipping_address, ''))) < 5 THEN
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

  SELECT is_active
  INTO v_store_active
  FROM public.stores
  WHERE id = p_store_id;

  IF NOT FOUND OR v_store_active IS NOT TRUE THEN
    RAISE EXCEPTION 'فروشگاه فعال نیست';
  END IF;

  SELECT jsonb_build_object(
    'store_id', p_store_id,
    'customer_name', trim(p_customer_name),
    'customer_phone', trim(p_customer_phone),
    'shipping_address', trim(p_shipping_address),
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

  /*
   * Lock the entire cart first, then all product keys in deterministic order.
   * This prevents concurrent tabs from inserting a phantom reservation while
   * checkout enumerates and clears the cart.
   */
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('cart:' || p_cart_id::text, 0)
  );

  FOR v_lock_product_id IN
    SELECT ids.product_id
    FROM (
      SELECT DISTINCT (e.value->>'product_id')::uuid AS product_id
      FROM jsonb_array_elements(p_items) AS e(value)
      UNION
      SELECT cr.product_id
      FROM public.cart_reservations cr
      WHERE cr.cart_id = p_cart_id
        AND cr.store_id = p_store_id
    ) AS ids
    ORDER BY ids.product_id
  LOOP
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(
        p_cart_id::text || ':' || v_lock_product_id::text,
        0
      )
    );
  END LOOP;

  INSERT INTO public.orders (
    store_id,
    customer_name,
    customer_phone,
    shipping_address,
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
    trim(p_shipping_address),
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
        'shipping_address', trim(p_shipping_address),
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

  /*
   * Lock reservation rows before product rows.
   * reserve_cart_item and release_expired_cart_reservations use the same
   * reservation -> product lock order to reduce deadlock risk.
   */
  FOR v_reservation IN
    SELECT cr.product_id, cr.quantity, cr.expires_at
    FROM public.cart_reservations cr
    WHERE cr.cart_id = p_cart_id
      AND cr.store_id = p_store_id
    ORDER BY cr.product_id
    FOR UPDATE
  LOOP
    IF v_reservation.expires_at <= now() THEN
      UPDATE public.products p
      SET stock = p.stock + v_reservation.quantity
      WHERE p.id = v_reservation.product_id
        AND p.store_id = p_store_id;

      DELETE FROM public.cart_reservations cr
      WHERE cr.cart_id = p_cart_id
        AND cr.store_id = p_store_id
        AND cr.product_id = v_reservation.product_id;
    END IF;
  END LOOP;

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

    IF NOT EXISTS (
      SELECT 1 FROM public.cart_reservations cr
      WHERE cr.cart_id = p_cart_id
        AND cr.store_id = p_store_id
        AND cr.product_id = v_item.product_id
        AND cr.quantity = v_item.quantity
        AND cr.expires_at > now()
      FOR UPDATE
    ) THEN
      RAISE EXCEPTION 'رزرو این کالا منقضی شده یا با تعداد سبد هماهنگ نیست: %', v_product.name;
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

    /* موجودی هنگام رزرو سبد کسر شده است؛ دوباره کسر نمی‌شود. */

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

  IF (SELECT count(*) FROM public.cart_reservations cr
      WHERE cr.cart_id = p_cart_id AND cr.store_id = p_store_id
        AND cr.expires_at > now()) <>
     (SELECT count(DISTINCT (e.value->>'product_id')::uuid)
      FROM jsonb_array_elements(p_items) AS e(value)) THEN
    RAISE EXCEPTION 'محتویات رزرو با سبد خرید یکسان نیست';
  END IF;

  DELETE FROM public.cart_reservations
  WHERE cart_id = p_cart_id AND store_id = p_store_id;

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
      updated_at = now()
  WHERE id = v_order_id;

  RETURN v_tracking_token;
END;
$function$
;

-- Expiry worker follows the same advisory -> reservation -> product lock order.
-- It rechecks expiry after acquiring the advisory lock so a renewed reservation
-- is never released based on a stale candidate scan.
CREATE OR REPLACE FUNCTION public.release_expired_cart_reservations()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_count integer := 0;
  v_candidate record;
  v_quantity integer;
BEGIN
  FOR v_candidate IN
    SELECT r.cart_id, r.product_id
    FROM public.cart_reservations r
    WHERE r.expires_at <= now()
    ORDER BY r.cart_id, r.product_id
  LOOP
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended('cart:' || v_candidate.cart_id::text, 0)
    );

    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(
        v_candidate.cart_id::text || ':' || v_candidate.product_id::text,
        0
      )
    );

    SELECT r.quantity
    INTO v_quantity
    FROM public.cart_reservations r
    WHERE r.cart_id = v_candidate.cart_id
      AND r.product_id = v_candidate.product_id
      AND r.expires_at <= now()
    FOR UPDATE;

    IF FOUND THEN
      UPDATE public.products p
      SET stock = p.stock + v_quantity
      WHERE p.id = v_candidate.product_id;

      DELETE FROM public.cart_reservations r
      WHERE r.cart_id = v_candidate.cart_id
        AND r.product_id = v_candidate.product_id
        AND r.expires_at <= now();

      v_count := v_count + 1;
    END IF;
  END LOOP;

  RETURN v_count;
END;
$function$
;
