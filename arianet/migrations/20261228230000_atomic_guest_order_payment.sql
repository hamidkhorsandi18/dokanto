-- Atomic guest checkout: order creation and payment-part creation share one transaction.
-- Apply only after the existing guest order and secure payment functions are present.
CREATE OR REPLACE FUNCTION public.create_guest_order_with_payment_parts_v1(
  p_cart_id uuid,
  p_store_id uuid,
  p_customer_name text,
  p_customer_phone text,
  p_shipping_address text,
  p_items jsonb,
  p_discount_code text,
  p_order_request_id uuid,
  p_fulfillment_method text,
  p_payment_request_id uuid,
  p_parts jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_method text;
  v_tracking_token uuid;
  v_payment_result jsonb;
BEGIN
  v_method := coalesce(nullif(trim(p_fulfillment_method), ''), 'delivery');

  IF p_order_request_id IS NULL OR p_payment_request_id IS NULL THEN
    RAISE EXCEPTION 'شناسه درخواست سفارش و پرداخت الزامی است';
  END IF;
  -- Fail before order creation if the secure payment RPC prerequisite is absent.
  IF to_regprocedure('public.create_guest_payment_parts_v1(uuid,text,uuid,jsonb)') IS NULL THEN
    RAISE EXCEPTION 'تابع امن ثبت اجزای پرداخت نسخه ۱ در پایگاه داده موجود نیست؛ سفارش ایجاد نشد';
  END IF;
  IF v_method NOT IN ('delivery', 'store_pickup') THEN
    RAISE EXCEPTION 'روش دریافت سفارش معتبر نیست';
  END IF;
  IF v_method = 'store_pickup' AND NOT EXISTS (
    SELECT 1 FROM public.stores
    WHERE id = p_store_id AND is_active IS TRUE
      AND accepts_store_pickup IS TRUE
  ) THEN
    RAISE EXCEPTION 'تحویل حضوری توسط این فروشگاه فعال نیست';
  END IF;
  IF p_parts IS NULL OR jsonb_typeof(p_parts) IS DISTINCT FROM 'array'
     OR jsonb_array_length(p_parts) = 0 THEN
    RAISE EXCEPTION 'حداقل یک جزء پرداخت الزامی است';
  END IF;
  IF to_regprocedure('public.create_guest_order_v6(uuid,uuid,text,text,text,jsonb,text,uuid,text)') IS NOT NULL THEN
    EXECUTE
      'SELECT public.create_guest_order_v6($1,$2,$3,$4,$5,$6,$7,$8,$9)'
      INTO v_tracking_token
      USING p_cart_id,p_store_id,p_customer_name,p_customer_phone,
            p_shipping_address,p_items,p_discount_code,p_order_request_id,v_method;
  ELSIF v_method = 'delivery'
    AND to_regprocedure('public.create_guest_order_v5(uuid,uuid,text,text,text,jsonb,text,uuid)') IS NOT NULL THEN
    EXECUTE
      'SELECT public.create_guest_order_v5($1,$2,$3,$4,$5,$6,$7,$8)'
      INTO v_tracking_token
      USING p_cart_id,p_store_id,p_customer_name,p_customer_phone,
            p_shipping_address,p_items,p_discount_code,p_order_request_id;
  ELSE
    RAISE EXCEPTION 'تابع ثبت سفارش سازگار در پایگاه داده موجود نیست';
  END IF;

  IF v_tracking_token IS NULL THEN
    RAISE EXCEPTION 'ثبت سفارش ناموفق بود';
  END IF;

  UPDATE public.orders
  SET fulfillment_method = v_method,
      shipping_address = CASE
        WHEN v_method = 'store_pickup' THEN 'تحویل حضوری از فروشگاه'
        ELSE p_shipping_address
      END,
      updated_at = now()
  WHERE tracking_token = v_tracking_token
    AND store_id = p_store_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'سفارش ایجادشده قابل بازیابی نیست';
  END IF;

  -- Any validation or payment-part failure raises an exception and rolls back
  -- the order, inventory reservation consumption, and payment rows together.
  v_payment_result := public.create_guest_payment_parts_v1(
    v_tracking_token,
    p_customer_phone,
    p_payment_request_id,
    p_parts
  );

  IF v_payment_result IS NULL THEN
    RAISE EXCEPTION 'ثبت اجزای پرداخت ناموفق بود';
  END IF;

  -- Verify persisted payment components against the final order total.
  IF (
    SELECT coalesce(sum(p.amount),0)
    FROM public.order_payment_parts AS p
    JOIN public.orders AS o ON o.id=p.order_id
    WHERE o.tracking_token=v_tracking_token
      AND p.store_id=p_store_id
      AND p.idempotency_key IS NOT NULL
  ) <> (
    SELECT o.final_amount
    FROM public.orders AS o
    WHERE o.tracking_token=v_tracking_token
      AND o.store_id=p_store_id
  ) THEN
    RAISE EXCEPTION 'مجموع اجزای پرداخت باید دقیقاً برابر مبلغ نهایی سفارش باشد';
  END IF;

  SELECT jsonb_build_object(
    'final_amount', o.final_amount,
    'parts', coalesce(jsonb_agg(
      jsonb_build_object(
        'payment_part_id', p.id,
        'method', p.method,
        'amount', p.amount,
        'status', p.status
      ) ORDER BY p.created_at, p.id
    ), '[]'::jsonb)
  )
  INTO v_payment_result
  FROM public.orders AS o
  LEFT JOIN public.order_payment_parts AS p ON p.order_id=o.id
  WHERE o.tracking_token=v_tracking_token
    AND o.store_id=p_store_id
  GROUP BY o.id, o.final_amount;

  IF jsonb_typeof(v_payment_result->'parts') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_payment_result->'parts') = 0 THEN
    RAISE EXCEPTION 'اجزای پرداخت سفارش ذخیره نشده‌اند';
  END IF;

  RETURN jsonb_build_object(
    'tracking_token', v_tracking_token,
    'payment', v_payment_result
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.create_guest_order_with_payment_parts_v1(
  uuid,uuid,text,text,text,jsonb,text,uuid,text,uuid,jsonb
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_guest_order_with_payment_parts_v1(
  uuid,uuid,text,text,text,jsonb,text,uuid,text,uuid,jsonb
) TO authenticated;
