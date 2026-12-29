-- آزمون یکپارچگی پرداخت ترکیبی دکانتو v2
-- فقط روی دیتابیس آزمایشی اجرا شود.
-- همه تغییرات داخل تراکنش هستند و در پایان ROLLBACK می‌شوند.
-- پیش‌نیاز: migration 20261227190000_secure_guest_payment_workflow_v2.sql اعمال شده باشد.

BEGIN;

DO $test$
DECLARE
  v_store_id uuid := '6d28c532-3cb8-4593-867a-f7629b9e3eb0';
  v_owner uuid;
  v_token uuid;
  v_credit_token uuid;
  v_cancel_token uuid;
  v_request_id uuid := gen_random_uuid();
  v_credit_request_id uuid := gen_random_uuid();
  v_cancel_request_id uuid := gen_random_uuid();
  v_expiry_request_id uuid := gen_random_uuid();
  v_expiry_retry_id uuid := gen_random_uuid();
  v_expiry_token uuid;
  v_expiry_part uuid;
  v_expiry_status text;
  v_partial_token uuid;
  v_partial_request_1 uuid := gen_random_uuid();
  v_partial_request_2 uuid := gen_random_uuid();
  v_credit_part uuid;
  v_cheque_part uuid;
  v_balance_summary jsonb;
  v_result jsonb;
  v_retry jsonb;
  v_changed_blocked boolean := false;
  v_wrong_phone_blocked boolean := false;
  v_short_sum_blocked boolean := false;
  v_duplicate_method_blocked boolean := false;
  v_parts uuid[];
  v_part_id uuid;
  v_reservation_status text;
  v_ledger_count integer;
  v_balance numeric;
  v_repayment_id uuid := gen_random_uuid();
BEGIN
  SELECT owner_id INTO v_owner FROM public.stores WHERE id=v_store_id FOR UPDATE;
  IF NOT FOUND OR v_owner IS NULL THEN
    RAISE EXCEPTION 'فروشگاه آزمایشی پیدا نشد یا مالک ندارد';
  END IF;

  UPDATE public.stores
  SET accepts_cash=true, accepts_cheque=true, accepts_credit=true
  WHERE id=v_store_id;

  -- آزمون مجموع دقیق و idempotency درخواست.
  INSERT INTO public.orders(
    store_id, customer_name, customer_phone, shipping_address,
    total_amount, discount_amount, final_amount
  )
  VALUES(v_store_id,'آزمون پرداخت','09111110001','نشانی آزمایشی',1000,0,1000)
  RETURNING tracking_token INTO v_token;

  v_result := public.create_guest_payment_parts_v2(
    v_token,'09111110001',v_request_id,
    '[{"method":"transfer","amount":400},{"method":"cheque","amount":600,"sayad_id":"TEST-SAYAD-001","due_date":"'||
    (current_date+30)::text||'","issuer_name":"آزمون"}]'::jsonb
  );
  v_retry := public.create_guest_payment_parts_v2(
    v_token,'09111110001',v_request_id,
    '[{"method":"transfer","amount":400},{"method":"cheque","amount":600,"sayad_id":"TEST-SAYAD-001","due_date":"'||
    (current_date+30)::text||'","issuer_name":"آزمون"}]'::jsonb
  );
  IF v_result IS DISTINCT FROM v_retry THEN
    RAISE EXCEPTION 'تکرار یک درخواست یکسان، نتیجه یکسان برنگرداند';
  END IF;
  IF jsonb_array_length(v_result->'parts') <> 2 THEN
    RAISE EXCEPTION 'تعداد اجزای پرداخت خروجی نادرست است';
  END IF;

  -- استفاده دوباره از request_id با payload متفاوت باید رد شود.
  BEGIN
    PERFORM public.create_guest_payment_parts_v2(
      v_token,'09111110001',v_request_id,
      '[{"method":"transfer","amount":500},{"method":"cheque","amount":500,"sayad_id":"TEST-SAYAD-001","due_date":"'||
      (current_date+30)::text||'","issuer_name":"آزمون"}]'::jsonb
    );
  EXCEPTION WHEN raise_exception THEN
    v_changed_blocked := true;
  END;
  IF NOT v_changed_blocked THEN
    RAISE EXCEPTION 'شناسه تکراری با payload متفاوت رد نشد';
  END IF;

  -- شماره اشتباه باید رد شود.
  BEGIN
    PERFORM public.create_guest_payment_parts_v2(
      v_token,'09222220002',gen_random_uuid(),
      '[{"method":"transfer","amount":1000}]'::jsonb
    );
  EXCEPTION WHEN raise_exception THEN
    v_wrong_phone_blocked := true;
  END;
  IF NOT v_wrong_phone_blocked THEN
    RAISE EXCEPTION 'شماره موبایل اشتباه پذیرفته شد';
  END IF;

  -- جمع کمتر از مبلغ سفارش باید رد شود.
  BEGIN
    PERFORM public.create_guest_payment_parts_v2(
      v_token,'09111110001',gen_random_uuid(),
      '[{"method":"transfer","amount":999}]'::jsonb
    );
  EXCEPTION WHEN raise_exception THEN
    v_short_sum_blocked := true;
  END;
  IF NOT v_short_sum_blocked THEN
    RAISE EXCEPTION 'مجموع کمتر از مبلغ سفارش پذیرفته شد';
  END IF;

  -- تکرار یک روش در یک درخواست باید رد شود.
  BEGIN
    PERFORM public.create_guest_payment_parts_v2(
      v_token,'09111110001',gen_random_uuid(),
      '[{"method":"transfer","amount":400},{"method":"transfer","amount":600}]'::jsonb
    );
  EXCEPTION WHEN raise_exception THEN
    v_duplicate_method_blocked := true;
  END;
  IF NOT v_duplicate_method_blocked THEN
    RAISE EXCEPTION 'روش پرداخت تکراری پذیرفته شد';
  END IF;

  -- برای تست‌های فروشنده، هویت مالک را فقط در همین تراکنش شبیه‌سازی می‌کنیم.
  PERFORM set_config('request.jwt.claim.sub',v_owner::text,true);
  PERFORM set_config(
    'request.jwt.claims',
    jsonb_build_object('sub',v_owner::text,'role','authenticated')::text,
    true
  );

  -- آزمون چک: تأیید فروشنده آن را due می‌کند؛ وصول، جزء را settled می‌کند.
  INSERT INTO public.orders(
    store_id, customer_name, customer_phone, shipping_address,
    total_amount, discount_amount, final_amount
  )
  VALUES(v_store_id,'آزمون چک','09111110003','نشانی آزمایشی',700,0,700)
  RETURNING tracking_token INTO v_credit_token;

  v_result := public.create_guest_payment_parts_v2(
    v_credit_token,'09111110003',gen_random_uuid(),
    '[{"method":"cheque","amount":700,"sayad_id":"TEST-SAYAD-002","due_date":"'||
    (current_date+30)::text||'"}]'::jsonb
  );
  v_part_id := (v_result->'parts'->0->>'payment_part_id')::uuid;
  PERFORM public.review_order_payment_part_v1(v_part_id,'approve','تأیید آزمایشی چک');
  IF (SELECT status FROM public.order_payment_parts WHERE id=v_part_id) <> 'due' THEN
    RAISE EXCEPTION 'تأیید چک باید جزء پرداخت را due کند';
  END IF;
  PERFORM public.mark_order_cheque_status_v1(v_part_id,'cleared','وصول آزمایشی');
  IF (SELECT status FROM public.order_payment_parts WHERE id=v_part_id) <> 'settled' THEN
    RAISE EXCEPTION 'وصول چک، جزء پرداخت را settled نکرد';
  END IF;

  -- ایجاد حساب اعتباری آزمایشی و رزرو اعتبار.
  INSERT INTO public.store_credit_accounts(
    store_id,customer_name,customer_phone,credit_limit,credit_due_days,is_active
  )
  VALUES(v_store_id,'مشتری اعتبار آزمایشی','09111110004',2000,30,true)
  ON CONFLICT (store_id,customer_phone) DO UPDATE
  SET credit_limit=2000,credit_due_days=30,is_active=true;

  INSERT INTO public.orders(
    store_id, customer_name, customer_phone, shipping_address,
    total_amount, discount_amount, final_amount
  )
  VALUES(v_store_id,'مشتری اعتبار آزمایشی','09111110004','نشانی آزمایشی',500,0,500)
  RETURNING tracking_token INTO v_credit_token;

  v_result := public.create_guest_payment_parts_v2(
    v_credit_token,'09111110004',v_credit_request_id,
    '[{"method":"store_credit","amount":500}]'::jsonb
  );
  v_part_id := (v_result->'parts'->0->>'payment_part_id')::uuid;
  SELECT status INTO v_reservation_status
  FROM public.store_credit_reservations WHERE payment_part_id=v_part_id;
  IF v_reservation_status <> 'active' THEN
    RAISE EXCEPTION 'رزرو اعتبار ایجاد نشد';
  END IF;

  PERFORM public.review_order_payment_part_v1(v_part_id,'approve','تأیید آزمایشی اعتبار');
  IF (SELECT status FROM public.order_payment_parts WHERE id=v_part_id) <> 'approved' THEN
    RAISE EXCEPTION 'تأیید اعتبار انجام نشد';
  END IF;
  SELECT count(*) INTO v_ledger_count
  FROM public.store_credit_ledger
  WHERE payment_part_id=v_part_id AND entry_type='charge' AND direction='debit';
  IF v_ledger_count <> 1 THEN
    RAISE EXCEPTION 'سند بدهی اعتبار باید دقیقاً یک بار ثبت شود';
  END IF;

  PERFORM public.record_store_credit_repayment_v1(
    (SELECT id FROM public.store_credit_accounts WHERE store_id=v_store_id AND customer_phone='09111110004'),
    200,v_repayment_id,'بازپرداخت آزمایشی'
  );
  SELECT coalesce(sum(CASE WHEN direction='debit' THEN amount ELSE -amount END),0)
  INTO v_balance
  FROM public.store_credit_ledger
  WHERE account_id=(SELECT id FROM public.store_credit_accounts WHERE store_id=v_store_id AND customer_phone='09111110004');
  IF v_balance <> 300 THEN
    RAISE EXCEPTION 'مانده بدهی پس از بازپرداخت نادرست است: %',v_balance;
  END IF;

  -- رزرو منقضی‌شده باید مستقل ثبت شود و درخواست جدید بتواند جایگزینش کند.
  INSERT INTO public.orders(
    store_id, customer_name, customer_phone, shipping_address,
    total_amount, discount_amount, final_amount
  )
  VALUES(v_store_id,'آزمون انقضای اعتبار','09111110004','نشانی آزمایشی',250,0,250)
  RETURNING tracking_token INTO v_expiry_token;

  v_result := public.create_guest_payment_parts_v2(
    v_expiry_token,'09111110004',v_expiry_request_id,
    '[{"method":"store_credit","amount":250}]'::jsonb
  );
  v_expiry_part := (v_result->'parts'->0->>'payment_part_id')::uuid;
  UPDATE public.store_credit_reservations
  SET expires_at=now()-interval '1 minute'
  WHERE payment_part_id=v_expiry_part;

  PERFORM public.expire_guest_credit_reservations_v1();
  SELECT status INTO v_expiry_status
  FROM public.order_payment_parts WHERE id=v_expiry_part;
  IF v_expiry_status <> 'rejected' THEN
    RAISE EXCEPTION 'رزرو منقضی‌شده باید جزء پرداخت را رد کند';
  END IF;

  v_result := public.create_guest_payment_parts_v2(
    v_expiry_token,'09111110004',v_expiry_retry_id,
    '[{"method":"store_credit","amount":250}]'::jsonb
  );
  IF (v_result->'parts'->0->>'payment_part_id')::uuid = v_expiry_part THEN
    RAISE EXCEPTION 'درخواست جدید باید جزء پرداخت تازه بسازد';
  END IF;

  -- لغو سفارش اعتباری باید سند بدهی را با رویداد reversal خنثی کند.
  UPDATE public.orders SET order_status='cancelled' WHERE tracking_token=v_credit_token;
  SELECT coalesce(sum(CASE WHEN direction='debit' THEN amount ELSE -amount END),0)
  INTO v_balance
  FROM public.store_credit_ledger
  WHERE account_id=(SELECT id FROM public.store_credit_accounts WHERE store_id=v_store_id AND customer_phone='09111110004');
  IF v_balance <> 0 THEN
    RAISE EXCEPTION 'لغو سفارش اعتباری بدهی را به‌درستی برنگرداند: %',v_balance;
  END IF;

  -- آزمون جایگزینی فقط بخش ردشده و پرداخت بر اساس مبلغ باقی‌مانده.
  INSERT INTO public.orders(
    store_id, customer_name, customer_phone, shipping_address,
    total_amount, discount_amount, final_amount
  )
  VALUES(v_store_id,'آزمون پرداخت جزئی','09111110004','نشانی آزمایشی',1000,0,1000)
  RETURNING tracking_token INTO v_partial_token;

  v_result := public.create_guest_payment_parts_v2(
    v_partial_token,'09111110004',v_partial_request_1,
    '[{"method":"store_credit","amount":400},{"method":"cheque","amount":600,"sayad_id":"TEST-SAYAD-003","due_date":"'||
    (current_date+30)::text||'"}]'::jsonb
  );

  SELECT (x->>'payment_part_id')::uuid INTO v_credit_part
  FROM jsonb_array_elements(v_result->'parts') AS item(value)
  WHERE item.value->>'method'='store_credit';

  SELECT (x->>'payment_part_id')::uuid INTO v_cheque_part
  FROM jsonb_array_elements(v_result->'parts') AS item(value)
  WHERE item.value->>'method'='cheque';

  PERFORM public.review_order_payment_part_v1(v_credit_part,'approve','تأیید اعتبار جزئی');
  PERFORM public.review_order_payment_part_v1(v_cheque_part,'reject','رد چک آزمایشی');

  v_result := public.create_guest_payment_parts_v2(
    v_partial_token,'09111110004',v_partial_request_2,
    '[{"method":"transfer","amount":600}]'::jsonb
  );

  IF jsonb_array_length(v_result->'parts')<>1
     OR (v_result->'parts'->0->>'amount')::numeric<>600 THEN
    RAISE EXCEPTION 'پرداخت مجدد باید فقط مبلغ باقی‌مانده ۶۰۰ را ثبت کند';
  END IF;

  v_balance_summary := public.get_guest_payment_balance_v1(v_partial_token,'09111110004');
  IF (v_balance_summary->>'remaining_amount')::numeric<>600
     OR (v_balance_summary->>'can_submit_more')::boolean IS NOT FALSE THEN
    RAISE EXCEPTION 'خلاصه مبلغ باقی‌مانده یا وضعیت انتظار پرداخت نادرست است';
  END IF;

  RAISE NOTICE 'آزمون‌های پرداخت ترکیبی، idempotency، چک، اعتبار، بازپرداخت، انقضا و جایگزینی جزء ردشده موفق بودند.';
END
$test$;

ROLLBACK;
