-- DOKANTO atomic guest checkout integration test.
-- Run only after migrations 20261227190000 and 20261228230000 are applied.
-- All test writes are enclosed in a transaction and rolled back at the end.

BEGIN;

DO $test$
DECLARE
  v_store_id uuid := '6d28c532-3cb8-4593-867a-f7629b9e3eb0';
  v_owner uuid;
  v_cart_id uuid;
  v_product_id uuid;
  v_bad_order_request uuid := gen_random_uuid();
  v_bad_payment_request uuid := gen_random_uuid();
  v_order_request uuid := gen_random_uuid();
  v_payment_request uuid := gen_random_uuid();
  v_tracking_token uuid;
  v_order_id uuid;
  v_final_amount numeric;
  v_payment_status text;
  v_part_count integer;
  v_result jsonb;
  v_retry jsonb;
  v_failed boolean := false;
  v_error text;
BEGIN
  SELECT s.owner_id
  INTO v_owner
  FROM public.stores AS s
  WHERE s.id = v_store_id AND s.is_active IS TRUE;

  IF NOT FOUND OR v_owner IS NULL THEN
    RAISE EXCEPTION 'فروشگاه آزمایشی فعال یا مالک آن پیدا نشد';
  END IF;

  -- Simulate an authenticated test identity only inside this rolled-back test.
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM set_config(
    'request.jwt.claims',
    jsonb_build_object('sub', v_owner::text, 'role', 'authenticated')::text,
    true
  );

  UPDATE public.stores
  SET accepts_cash = true
  WHERE id = v_store_id;

  v_cart_id := public.get_or_create_guest_cart(v_store_id);

  IF EXISTS (
    SELECT 1
    FROM public.cart_reservations AS r
    WHERE r.cart_id = v_cart_id
  ) THEN
    RAISE EXCEPTION 'سبد آزمایشی رزرو فعال دارد؛ ابتدا آن را خالی کنید';
  END IF;

  INSERT INTO public.products(
    store_id, name, description, price, stock, is_active
  )
  VALUES (
    v_store_id, 'محصول آزمون تراکنش', 'فقط برای آزمون rollback', 1000, 10, true
  )
  RETURNING id INTO v_product_id;

  PERFORM public.reserve_guest_cart_item(
    v_cart_id, v_store_id, v_product_id, 1
  );

  -- A wrong payment sum must fail and roll back the order creation itself.
  BEGIN
    PERFORM public.create_guest_order_with_payment_parts_v1(
      v_cart_id,
      v_store_id,
      'مشتری آزمون',
      '09111110001',
      'نشانی آزمایشی',
      jsonb_build_array(jsonb_build_object(
        'product_id', v_product_id,
        'quantity', 1
      )),
      NULL,
      v_bad_order_request,
      'delivery',
      v_bad_payment_request,
      '[{"method":"transfer","amount":999}]'::jsonb
    );
    RAISE EXCEPTION 'ATOMIC_TEST_EXPECTED_FAILURE';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_error = MESSAGE_TEXT;
    IF v_error = 'ATOMIC_TEST_EXPECTED_FAILURE' THEN
      RAISE;
    END IF;
    v_failed := true;
  END;

  IF NOT v_failed THEN
    RAISE EXCEPTION 'مجموع اشتباه پرداخت رد نشد';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.orders
    WHERE store_id = v_store_id
      AND idempotency_key = v_bad_order_request
  ) THEN
    RAISE EXCEPTION 'سفارش با پرداخت نامعتبر باقی ماند؛ rollback ناقص است';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.cart_reservations
    WHERE cart_id = v_cart_id
      AND product_id = v_product_id
      AND quantity = 1
  ) THEN
    RAISE EXCEPTION 'رزرو سبد پس از شکست پرداخت بازیابی نشد';
  END IF;

  -- A correct payment sum must create exactly one order and one payment part.
  v_result := public.create_guest_order_with_payment_parts_v1(
    v_cart_id,
    v_store_id,
    'مشتری آزمون',
    '09111110001',
    'نشانی آزمایشی',
    jsonb_build_array(jsonb_build_object(
      'product_id', v_product_id,
      'quantity', 1
    )),
    NULL,
    v_order_request,
    'delivery',
    v_payment_request,
    '[{"method":"transfer","amount":1000}]'::jsonb
  );

  v_tracking_token := (v_result->>'tracking_token')::uuid;
  IF v_tracking_token IS NULL
     OR jsonb_array_length(v_result->'payment'->'parts') <> 1 THEN
    RAISE EXCEPTION 'پاسخ سفارش یا جزء پرداخت معتبر نیست: %', v_result;
  END IF;

  SELECT o.id, o.final_amount, o.payment_status
  INTO v_order_id, v_final_amount, v_payment_status
  FROM public.orders AS o
  WHERE o.tracking_token = v_tracking_token
    AND o.store_id = v_store_id;

  IF NOT FOUND OR v_final_amount <> 1000 OR v_payment_status <> 'submitted' THEN
    RAISE EXCEPTION 'سفارش و وضعیت پرداخت نهایی نادرست است';
  END IF;

  SELECT count(*)::integer
  INTO v_part_count
  FROM public.order_payment_parts AS p
  WHERE p.order_id = v_order_id;

  IF v_part_count <> 1 THEN
    RAISE EXCEPTION 'تعداد اجزای پرداخت باید دقیقاً یک باشد';
  END IF;

  -- Repeating the same order/payment request must return the same result.
  v_retry := public.create_guest_order_with_payment_parts_v1(
    v_cart_id,
    v_store_id,
    'مشتری آزمون',
    '09111110001',
    'نشانی آزمایشی',
    jsonb_build_array(jsonb_build_object(
      'product_id', v_product_id,
      'quantity', 1
    )),
    NULL,
    v_order_request,
    'delivery',
    v_payment_request,
    '[{"method":"transfer","amount":1000}]'::jsonb
  );

  IF v_retry IS DISTINCT FROM v_result THEN
    RAISE EXCEPTION 'تکرار درخواست یکسان، نتیجه یکسان برنگرداند';
  END IF;

  RAISE NOTICE 'آزمون اتمیک موفق: خطای پرداخت سفارش را rollback کرد؛ پرداخت معتبر و retry بدون سفارش/جزء تکراری انجام شد.';
END
$test$;

ROLLBACK;
