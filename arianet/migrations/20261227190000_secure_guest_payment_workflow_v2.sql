-- DOKANTO payment workflow v2.
-- Adds request-level idempotency, expiring credit reservations, private receipt
-- metadata submission, owner-only review, cheque settlement and credit ledger writes.
-- No public table write policies are added; all writes go through SECURITY DEFINER functions.

ALTER TABLE public.store_credit_accounts
  ADD COLUMN IF NOT EXISTS credit_due_days integer NOT NULL DEFAULT 30;

DO $constraint$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'store_credit_accounts_credit_due_days_check'
      AND conrelid = 'public.store_credit_accounts'::regclass
  ) THEN
    ALTER TABLE public.store_credit_accounts
      ADD CONSTRAINT store_credit_accounts_credit_due_days_check
      CHECK (credit_due_days BETWEEN 1 AND 365);
  END IF;
END
$constraint$;

CREATE TABLE IF NOT EXISTS public.guest_payment_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  request_id uuid NOT NULL,
  payload jsonb NOT NULL,
  result jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT guest_payment_requests_order_request_unique UNIQUE (order_id, request_id)
);

ALTER TABLE public.guest_payment_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.guest_payment_requests FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS public.store_credit_reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_part_id uuid NOT NULL UNIQUE REFERENCES public.order_payment_parts(id) ON DELETE RESTRICT,
  account_id uuid NOT NULL REFERENCES public.store_credit_accounts(id) ON DELETE RESTRICT,
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE RESTRICT,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  amount numeric(14,0) NOT NULL CHECK (amount > 0 AND amount = trunc(amount)),
  status text NOT NULL DEFAULT 'active'
    CHECK (status IN ('active','consumed','released','expired')),
  idempotency_key uuid NOT NULL,
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT store_credit_reservations_account_request_unique UNIQUE (account_id, idempotency_key)
);

ALTER TABLE public.store_credit_reservations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.store_credit_reservations FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS public.store_credit_repayment_allocations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  repayment_ledger_id uuid NOT NULL REFERENCES public.store_credit_ledger(id) ON DELETE RESTRICT,
  charge_ledger_id uuid NOT NULL REFERENCES public.store_credit_ledger(id) ON DELETE RESTRICT,
  account_id uuid NOT NULL REFERENCES public.store_credit_accounts(id) ON DELETE RESTRICT,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  amount numeric(14,0) NOT NULL CHECK (amount > 0 AND amount = trunc(amount)),
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT store_credit_repayment_allocations_unique UNIQUE (repayment_ledger_id, charge_ledger_id)
);

ALTER TABLE public.store_credit_repayment_allocations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.store_credit_repayment_allocations FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.normalize_iran_phone(p_phone text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path TO 'pg_catalog'
AS $function$
  SELECT CASE
    WHEN left(digits, 4) = '0098' THEN '0' || substr(digits, 5)
    WHEN left(digits, 2) = '98' AND length(digits) = 12 THEN '0' || substr(digits, 3)
    WHEN length(digits) = 10 THEN '0' || digits
    ELSE digits
  END
  FROM (
    SELECT regexp_replace(
      translate(
        coalesce(p_phone, ''),
        '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩',
        '01234567890123456789'
      ),
      '[^0-9]', '', 'g'
    ) AS digits
  ) AS normalized;
$function$;

REVOKE ALL ON FUNCTION public.normalize_iran_phone(text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.release_expired_store_credit_reservations()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_count integer;
BEGIN
  WITH expired AS (
    UPDATE public.store_credit_reservations
    SET status = 'expired'
    WHERE status = 'active'
      AND expires_at <= now()
    RETURNING payment_part_id, order_id
  ), parts AS (
    UPDATE public.order_payment_parts p
    SET status = 'rejected',
        review_note = coalesce(p.review_note, 'رزرو اعتبار منقضی شد'),
        updated_at = now()
    FROM expired e
    WHERE p.id = e.payment_part_id
      AND p.status IN ('pending','submitted')
    RETURNING p.order_id
  )
  SELECT count(*)::integer INTO v_count FROM expired;

  UPDATE public.orders o
  SET payment_status = 'rejected',
      updated_at = now()
  WHERE o.id IN (
    SELECT DISTINCT e.order_id
    FROM public.store_credit_reservations e
    WHERE e.status = 'expired'
      AND e.expires_at <= now()
  )
  AND o.payment_status <> 'paid';

  RETURN coalesce(v_count, 0);
END;
$function$;

REVOKE ALL ON FUNCTION public.release_expired_store_credit_reservations() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.create_guest_payment_parts_v2(
  p_tracking_token uuid,
  p_phone text,
  p_request_id uuid,
  p_parts jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_order record;
  v_store record;
  v_existing record;
  v_part record;
  v_account record;
  v_phone text;
  v_payload jsonb;
  v_result jsonb := '[]'::jsonb;
  v_final_result jsonb;
  v_method text;
  v_amount numeric;
  v_sum numeric;
  v_key_hash text;
  v_part_key uuid;
  v_part_id uuid;
  v_balance numeric;
  v_overdue_gross numeric;
  v_credits numeric;
  v_overdue numeric;
  v_reserved numeric;
  v_available numeric;
BEGIN
  IF p_tracking_token IS NULL OR p_request_id IS NULL
     OR p_phone IS NULL OR length(trim(p_phone)) < 5 THEN
    RAISE EXCEPTION 'اطلاعات پرداخت معتبر نیست';
  END IF;

  IF p_parts IS NULL OR jsonb_typeof(p_parts) IS DISTINCT FROM 'array'
     OR jsonb_array_length(p_parts) = 0 THEN
    RAISE EXCEPTION 'اجزای پرداخت را وارد کنید';
  END IF;

  v_phone := public.normalize_iran_phone(p_phone);
  IF length(v_phone) < 10 THEN
    RAISE EXCEPTION 'شماره موبایل معتبر نیست';
  END IF;

  SELECT o.id, o.store_id, o.customer_phone, o.final_amount, o.order_status
  INTO v_order
  FROM public.orders AS o
  WHERE o.tracking_token = p_tracking_token
  FOR UPDATE;

  IF NOT FOUND OR public.normalize_iran_phone(v_order.customer_phone) <> v_phone THEN
    RAISE EXCEPTION 'سفارش پیدا نشد یا اطلاعات مشتری مطابقت ندارد';
  END IF;
  IF v_order.order_status = 'cancelled' THEN
    RAISE EXCEPTION 'سفارش لغو شده و قابل پرداخت نیست';
  END IF;
  IF v_order.final_amount <= 0 OR v_order.final_amount <> trunc(v_order.final_amount) THEN
    RAISE EXCEPTION 'مبلغ سفارش باید عدد صحیح به تومان باشد';
  END IF;

  SELECT s.accepts_cash, s.accepts_cheque, s.accepts_credit
  INTO v_store
  FROM public.stores AS s
  WHERE s.id = v_order.store_id AND s.is_active IS TRUE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'فروشگاه فعال نیست';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_parts) AS e(value)
    WHERE jsonb_typeof(e.value) IS DISTINCT FROM 'object'
       OR coalesce(e.value->>'method','') NOT IN ('transfer','cheque','store_credit')
       OR coalesce(e.value->>'amount','') !~ '^[1-9][0-9]*$'
  ) THEN
    RAISE EXCEPTION 'روش یا مبلغ یکی از اجزای پرداخت نامعتبر است';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_parts) AS e(value)
    WHERE (e.value->>'amount')::numeric > 99999999999999
  ) THEN
    RAISE EXCEPTION 'مبلغ جزء پرداخت بیش از حد مجاز است';
  END IF;

  IF EXISTS (
    SELECT e.value->>'method'
    FROM jsonb_array_elements(p_parts) AS e(value)
    GROUP BY e.value->>'method'
    HAVING count(*) > 1
  ) THEN
    RAISE EXCEPTION 'هر روش پرداخت را فقط یک بار وارد کنید';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_parts) AS e(value)
    WHERE e.value->>'method' = 'cheque'
      AND (
        length(trim(coalesce(e.value->>'sayad_id',''))) < 1
        OR length(trim(coalesce(e.value->>'sayad_id',''))) > 64
        OR coalesce(e.value->>'due_date','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}

  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_parts) AS e(value)
    WHERE e.value->>'method' = 'transfer'
  ) AND v_store.accepts_cash IS NOT TRUE THEN
    RAISE EXCEPTION 'پرداخت کارت‌به‌کارت توسط فروشگاه فعال نیست';
  END IF;

  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_parts) AS e(value)
    WHERE e.value->>'method' = 'cheque'
  ) AND v_store.accepts_cheque IS NOT TRUE THEN
    RAISE EXCEPTION 'پرداخت با چک توسط فروشگاه فعال نیست';
  END IF;

  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_parts) AS e(value)
    WHERE e.value->>'method' = 'store_credit'
  ) AND v_store.accepts_credit IS NOT TRUE THEN
    RAISE EXCEPTION 'خرید اعتباری توسط فروشگاه فعال نیست';
  END IF;

  SELECT sum((e.value->>'amount')::numeric)
  INTO v_sum
  FROM jsonb_array_elements(p_parts) AS e(value);

  IF v_sum <> v_order.final_amount THEN
    RAISE EXCEPTION 'مجموع اجزای پرداخت باید دقیقاً برابر مبلغ نهایی سفارش باشد';
  END IF;

  SELECT jsonb_build_object(
    'parts',
    jsonb_agg(
      jsonb_build_object(
        'method', e.value->>'method',
        'amount', (e.value->>'amount')::numeric,
        'sayad_id', nullif(trim(coalesce(e.value->>'sayad_id','')), ''),
        'due_date', nullif(trim(coalesce(e.value->>'due_date','')), ''),
        'issuer_name', nullif(trim(coalesce(e.value->>'issuer_name','')), '')
      )
      ORDER BY e.value->>'method'
    )
  )
  INTO v_payload
  FROM jsonb_array_elements(p_parts) AS e(value);

  INSERT INTO public.guest_payment_requests(order_id, request_id, payload)
  VALUES (v_order.id, p_request_id, v_payload)
  ON CONFLICT (order_id, request_id) DO NOTHING;

  SELECT r.payload, r.result
  INTO v_existing
  FROM public.guest_payment_requests AS r
  WHERE r.order_id = v_order.id AND r.request_id = p_request_id
  FOR UPDATE;

  IF v_existing.payload IS DISTINCT FROM v_payload THEN
    RAISE EXCEPTION 'شناسه درخواست پرداخت قبلاً با اطلاعات دیگری استفاده شده است';
  END IF;
  IF v_existing.result IS NOT NULL THEN
    RETURN v_existing.result;
  END IF;

  PERFORM public.release_expired_store_credit_reservations();

  IF EXISTS (
    SELECT 1 FROM public.order_payment_parts
    WHERE order_id = v_order.id
      AND status IN ('pending','submitted','approved','due','settled')
  ) THEN
    RAISE EXCEPTION 'برای این سفارش اجزای پرداخت فعال یا تأییدشده وجود دارد';
  END IF;

  UPDATE public.order_payment_parts
  SET status='cancelled',
      review_note=coalesce(review_note,'درخواست پرداخت جدید مشتری'),
      updated_at=now()
  WHERE order_id=v_order.id AND status='rejected';

  FOR v_part IN
    SELECT e.value
    FROM jsonb_array_elements(p_parts) AS e(value)
    ORDER BY e.value->>'method'
  LOOP
    v_method := v_part.value->>'method';
    v_amount := (v_part.value->>'amount')::numeric;
    v_key_hash := pg_catalog.md5(p_request_id::text || ':' || v_method);
    v_part_key := (
      substr(v_key_hash,1,8)||'-'||substr(v_key_hash,9,4)||'-'||
      substr(v_key_hash,13,4)||'-'||substr(v_key_hash,17,4)||'-'||
      substr(v_key_hash,21,12)
    )::uuid;

    INSERT INTO public.order_payment_parts(
      order_id, store_id, method, amount, status, idempotency_key
    )
    VALUES (
      v_order.id, v_order.store_id, v_method, v_amount, 'pending', v_part_key
    )
    ON CONFLICT (order_id, idempotency_key) DO NOTHING
    RETURNING id INTO v_part_id;

    IF v_part_id IS NULL THEN
      SELECT p.id INTO v_part_id
      FROM public.order_payment_parts AS p
      WHERE p.order_id = v_order.id AND p.idempotency_key = v_part_key
      FOR UPDATE;
    END IF;

    IF v_method = 'cheque' THEN
      INSERT INTO public.order_cheques(
        payment_part_id, sayad_id, due_date, issuer_name, status
      )
      VALUES (
        v_part_id,
        trim(v_part.value->>'sayad_id'),
        (v_part.value->>'due_date')::date,
        nullif(trim(coalesce(v_part.value->>'issuer_name','')), ''),
        'submitted'
      )
      ON CONFLICT (payment_part_id) DO NOTHING;
    ELSIF v_method = 'store_credit' THEN
      SELECT a.*
      INTO v_account
      FROM public.store_credit_accounts AS a
      WHERE a.store_id = v_order.store_id
        AND public.normalize_iran_phone(a.customer_phone) = v_phone
      FOR UPDATE;

      IF NOT FOUND OR v_account.is_active IS NOT TRUE THEN
        RAISE EXCEPTION 'حساب اعتباری فعال برای این شماره موبایل پیدا نشد';
      END IF;

      SELECT
        coalesce(sum(CASE WHEN l.direction='debit' THEN l.amount ELSE -l.amount END),0),
        coalesce(sum(l.amount) FILTER (WHERE l.direction='debit' AND l.due_date IS NOT NULL AND l.due_date < current_date),0),
        coalesce(sum(l.amount) FILTER (WHERE l.direction='credit'),0)
      INTO v_balance, v_overdue_gross, v_credits
      FROM public.store_credit_ledger AS l
      WHERE l.account_id = v_account.id;

      v_overdue := greatest(0, coalesce(v_overdue_gross,0)-coalesce(v_credits,0));

      IF v_overdue > 0 THEN
        RAISE EXCEPTION 'به دلیل بدهی سررسیدگذشته، خرید اعتباری جدید امکان‌پذیر نیست';
      END IF;

      SELECT coalesce(sum(r.amount),0)
      INTO v_reserved
      FROM public.store_credit_reservations AS r
      WHERE r.account_id = v_account.id
        AND r.status = 'active'
        AND r.expires_at > now();

      v_available := v_account.credit_limit - coalesce(v_balance,0) - coalesce(v_reserved,0);
      IF v_available < v_amount THEN
        RAISE EXCEPTION 'مانده اعتبار برای این سفارش کافی نیست';
      END IF;

      INSERT INTO public.store_credit_reservations(
        payment_part_id, account_id, store_id, order_id,
        amount, status, idempotency_key, expires_at
      )
      VALUES (
        v_part_id, v_account.id, v_order.store_id, v_order.id,
        v_amount, 'active', v_part_key, now()+interval '24 hours'
      )
      ON CONFLICT (payment_part_id) DO NOTHING;
    END IF;

    v_result := v_result || jsonb_build_array(
      jsonb_build_object(
        'payment_part_id', v_part_id,
        'method', v_method,
        'amount', v_amount,
        'status', 'pending'
      )
    );
  END LOOP;

  v_final_result := jsonb_build_object(
    'order_id', v_order.id,
    'tracking_token', p_tracking_token,
    'final_amount', v_order.final_amount,
    'parts', v_result
  );

  UPDATE public.guest_payment_requests
  SET result = v_final_result
  WHERE order_id = v_order.id AND request_id = p_request_id;

  UPDATE public.orders
  SET payment_status = 'submitted',
      updated_at = now()
  WHERE id = v_order.id;

  RETURN v_final_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.submit_guest_transfer_receipt_v1(
  p_tracking_token uuid,
  p_phone text,
  p_payment_part_id uuid,
  p_request_id uuid,
  p_content_type text,
  p_receipt_path text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_order record;
  v_part record;
  v_phone text;
  v_extension text;
  v_expected_path text;
  v_receipt_id uuid;
  v_existing_receipt record;
BEGIN
  IF p_tracking_token IS NULL OR p_payment_part_id IS NULL OR p_request_id IS NULL
     OR p_content_type IS NULL
     OR p_content_type NOT IN ('image/jpeg','image/png','image/webp') THEN
    RAISE EXCEPTION 'اطلاعات رسید معتبر نیست';
  END IF;

  v_phone := public.normalize_iran_phone(p_phone);

  SELECT o.id, o.store_id, o.customer_phone, o.order_status
  INTO v_order
  FROM public.orders AS o
  WHERE o.tracking_token = p_tracking_token
  FOR UPDATE;

  IF NOT FOUND OR public.normalize_iran_phone(v_order.customer_phone) <> v_phone THEN
    RAISE EXCEPTION 'سفارش پیدا نشد یا اطلاعات مشتری مطابقت ندارد';
  END IF;
  IF v_order.order_status = 'cancelled' THEN
    RAISE EXCEPTION 'سفارش لغو شده و قابل پرداخت نیست';
  END IF;

  SELECT p.id, p.order_id, p.store_id, p.method, p.amount, p.status
  INTO v_part
  FROM public.order_payment_parts AS p
  WHERE p.id = p_payment_part_id
    AND p.order_id = v_order.id
    AND p.store_id = v_order.store_id
  FOR UPDATE;

  IF NOT FOUND OR v_part.method <> 'transfer'
     OR v_part.status NOT IN ('pending','submitted') THEN
    RAISE EXCEPTION 'جزء پرداخت کارت‌به‌کارت معتبر نیست';
  END IF;

  v_extension := CASE p_content_type
    WHEN 'image/jpeg' THEN 'jpg'
    WHEN 'image/png' THEN 'png'
    ELSE 'webp'
  END;
  v_expected_path := 'orders/'||v_order.id::text||'/payments/'||
    v_part.id::text||'/'||p_request_id::text||'.'||v_extension;

  IF p_receipt_path IS DISTINCT FROM v_expected_path THEN
    RAISE EXCEPTION 'مسیر رسید با مجوز بارگذاری مطابقت ندارد';
  END IF;

  SELECT r.id, r.receipt_storage_path
  INTO v_existing_receipt
  FROM public.order_payment_receipts AS r
  WHERE r.payment_part_id = v_part.id
    AND r.status = 'pending'
  ORDER BY r.submitted_at DESC
  LIMIT 1
  FOR UPDATE;

  IF FOUND THEN
    IF v_existing_receipt.receipt_storage_path = v_expected_path THEN
      RETURN jsonb_build_object(
        'receipt_id', v_existing_receipt.id,
        'payment_part_id', v_part.id,
        'status', 'pending'
      );
    END IF;
    RAISE EXCEPTION 'برای این جزء پرداخت یک رسید در انتظار بررسی وجود دارد';
  END IF;

  INSERT INTO public.order_payment_receipts(
    order_id, amount, receipt_storage_path, status, payment_part_id
  )
  VALUES (
    v_order.id, v_part.amount, v_expected_path, 'pending', v_part.id
  )
  ON CONFLICT (receipt_storage_path) DO NOTHING
  RETURNING id INTO v_receipt_id;

  IF v_receipt_id IS NULL THEN
    SELECT r.id INTO v_receipt_id
    FROM public.order_payment_receipts AS r
    WHERE r.receipt_storage_path = v_expected_path
      AND r.order_id = v_order.id
      AND r.payment_part_id = v_part.id;
  END IF;

  IF v_receipt_id IS NULL THEN
    RAISE EXCEPTION 'ثبت اطلاعات رسید ناموفق بود';
  END IF;

  UPDATE public.order_payment_parts
  SET status = 'submitted', updated_at = now()
  WHERE id = v_part.id AND status IN ('pending','submitted');

  UPDATE public.orders
  SET payment_status = 'submitted', updated_at = now()
  WHERE id = v_order.id;

  RETURN jsonb_build_object(
    'receipt_id', v_receipt_id,
    'payment_part_id', v_part.id,
    'status', 'pending'
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.review_order_payment_part_v1(
  p_payment_part_id uuid,
  p_decision text,
  p_review_note text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_user uuid := auth.uid();
  v_part record;
  v_owner uuid;
  v_order_status text;
  v_reservation record;
  v_account record;
  v_balance numeric;
  v_overdue_gross numeric;
  v_credits numeric;
  v_overdue numeric;
  v_reserved numeric;
  v_new_payment_status text;
  v_note text := nullif(trim(coalesce(p_review_note,'')), '');
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'ورود فروشنده الزامی است';
  END IF;
  IF p_decision IS NULL OR p_decision NOT IN ('approve','reject') THEN
    RAISE EXCEPTION 'تصمیم بررسی معتبر نیست';
  END IF;

  SELECT p.* INTO v_part
  FROM public.order_payment_parts AS p
  WHERE p.id = p_payment_part_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'جزء پرداخت پیدا نشد';
  END IF;

  SELECT s.owner_id, o.order_status
  INTO v_owner, v_order_status
  FROM public.stores AS s
  JOIN public.orders AS o ON o.store_id = s.id
  WHERE s.id = v_part.store_id AND o.id = v_part.order_id
  FOR UPDATE OF o;

  IF NOT FOUND OR v_owner IS DISTINCT FROM v_user THEN
    RAISE EXCEPTION 'این پرداخت متعلق به فروشگاه شما نیست';
  END IF;
  IF v_order_status = 'cancelled' THEN
    RAISE EXCEPTION 'سفارش لغو شده است';
  END IF;
  IF v_part.status NOT IN ('pending','submitted') THEN
    RAISE EXCEPTION 'این جزء پرداخت قبلاً بررسی یا نهایی شده است';
  END IF;

  IF v_part.method = 'transfer' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.order_payment_receipts r
      WHERE r.payment_part_id = v_part.id AND r.status = 'pending'
      FOR UPDATE
    ) THEN
      RAISE EXCEPTION 'رسید در انتظار بررسی برای این پرداخت وجود ندارد';
    END IF;

    UPDATE public.order_payment_receipts
    SET status = CASE WHEN p_decision='approve' THEN 'approved' ELSE 'rejected' END,
        reviewed_at = now(),
        reviewed_by = v_user,
        review_note = v_note
    WHERE payment_part_id = v_part.id
      AND status = 'pending';

    UPDATE public.order_payment_parts
    SET status = CASE WHEN p_decision='approve' THEN 'approved' ELSE 'rejected' END,
        approved_by = CASE WHEN p_decision='approve' THEN v_user ELSE NULL END,
        approved_at = CASE WHEN p_decision='approve' THEN now() ELSE NULL END,
        review_note = v_note,
        updated_at = now()
    WHERE id = v_part.id;

  ELSIF v_part.method = 'cheque' THEN
    IF p_decision = 'approve' THEN
      UPDATE public.order_cheques
      SET status = 'accepted',
          accepted_by = v_user,
          accepted_at = now(),
          review_note = v_note,
          updated_at = now()
      WHERE payment_part_id = v_part.id
        AND status = 'submitted';
      IF NOT FOUND THEN
        RAISE EXCEPTION 'چک در انتظار بررسی پیدا نشد';
      END IF;

      UPDATE public.order_payment_parts
      SET status = 'due',
          review_note = v_note,
          updated_at = now()
      WHERE id = v_part.id;
    ELSE
      UPDATE public.order_cheques
      SET status = 'rejected',
          review_note = v_note,
          updated_at = now()
      WHERE payment_part_id = v_part.id
        AND status = 'submitted';
      IF NOT FOUND THEN
        RAISE EXCEPTION 'چک در انتظار بررسی پیدا نشد';
      END IF;

      UPDATE public.order_payment_parts
      SET status = 'rejected',
          review_note = v_note,
          updated_at = now()
      WHERE id = v_part.id;
    END IF;

  ELSIF v_part.method = 'store_credit' THEN
    SELECT r.* INTO v_reservation
    FROM public.store_credit_reservations AS r
    WHERE r.payment_part_id = v_part.id
    FOR UPDATE;

    IF NOT FOUND OR v_reservation.status <> 'active'
       OR v_reservation.expires_at <= now() THEN
      RAISE EXCEPTION 'رزرو اعتبار معتبر نیست یا منقضی شده است';
    END IF;

    IF p_decision = 'approve' THEN
      SELECT a.* INTO v_account
      FROM public.store_credit_accounts AS a
      WHERE a.id = v_reservation.account_id
      FOR UPDATE;

      IF NOT FOUND OR v_account.is_active IS NOT TRUE THEN
        RAISE EXCEPTION 'حساب اعتباری فعال نیست';
      END IF;

      SELECT
        coalesce(sum(CASE WHEN l.direction='debit' THEN l.amount ELSE -l.amount END),0),
        coalesce(sum(l.amount) FILTER (WHERE l.direction='debit' AND l.due_date IS NOT NULL AND l.due_date < current_date),0),
        coalesce(sum(l.amount) FILTER (WHERE l.direction='credit'),0)
      INTO v_balance, v_overdue_gross, v_credits
      FROM public.store_credit_ledger AS l
      WHERE l.account_id = v_account.id;

      v_overdue := greatest(0, coalesce(v_overdue_gross,0)-coalesce(v_credits,0));
      IF v_overdue > 0 THEN
        RAISE EXCEPTION 'مشتری بدهی سررسیدگذشته دارد';
      END IF;

      SELECT coalesce(sum(r.amount),0)
      INTO v_reserved
      FROM public.store_credit_reservations AS r
      WHERE r.account_id = v_account.id
        AND r.status = 'active'
        AND r.expires_at > now();

      IF v_account.credit_limit - coalesce(v_balance,0) - coalesce(v_reserved,0) < 0 THEN
        RAISE EXCEPTION 'سقف اعتبار مشتری کافی نیست';
      END IF;

      INSERT INTO public.store_credit_ledger(
        account_id, store_id, order_id, payment_part_id,
        entry_type, amount, direction, due_date,
        idempotency_key, created_by, note
      )
      VALUES (
        v_account.id, v_reservation.store_id, v_reservation.order_id, v_part.id,
        'charge', v_reservation.amount, 'debit',
        current_date + v_account.credit_due_days,
        v_reservation.id, v_user, 'تأیید خرید اعتباری'
      )
      ON CONFLICT (account_id, idempotency_key) DO NOTHING;

      UPDATE public.store_credit_reservations
      SET status = 'consumed'
      WHERE id = v_reservation.id AND status = 'active';

      UPDATE public.order_payment_parts
      SET status = 'approved',
          approved_by = v_user,
          approved_at = now(),
          review_note = v_note,
          updated_at = now()
      WHERE id = v_part.id;
    ELSE
      UPDATE public.store_credit_reservations
      SET status = 'released'
      WHERE id = v_reservation.id AND status = 'active';

      UPDATE public.order_payment_parts
      SET status = 'rejected',
          review_note = v_note,
          updated_at = now()
      WHERE id = v_part.id;
    END IF;
  ELSE
    RAISE EXCEPTION 'روش پرداخت پشتیبانی نمی‌شود';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.order_payment_parts
    WHERE order_id = v_part.order_id AND status = 'rejected'
  ) THEN
    v_new_payment_status := 'rejected';
  ELSIF NOT EXISTS (
    SELECT 1 FROM public.order_payment_parts
    WHERE order_id = v_part.order_id AND status NOT IN ('approved','settled')
  ) THEN
    v_new_payment_status := 'paid';
  ELSE
    v_new_payment_status := 'submitted';
  END IF;

  UPDATE public.orders
  SET payment_status = v_new_payment_status,
      updated_at = now()
  WHERE id = v_part.order_id;

  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.mark_order_cheque_status_v1(
  p_payment_part_id uuid,
  p_new_status text,
  p_review_note text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_user uuid := auth.uid();
  v_part record;
  v_owner uuid;
  v_note text := nullif(trim(coalesce(p_review_note,'')), '');
  v_new_payment_status text;
BEGIN
  IF v_user IS NULL OR p_new_status IS NULL OR p_new_status NOT IN ('cleared','bounced') THEN
    RAISE EXCEPTION 'اطلاعات وضعیت چک معتبر نیست';
  END IF;

  SELECT p.* INTO v_part
  FROM public.order_payment_parts AS p
  WHERE p.id = p_payment_part_id AND p.method = 'cheque'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'جزء پرداخت چک پیدا نشد';
  END IF;

  SELECT s.owner_id INTO v_owner
  FROM public.stores AS s
  WHERE s.id = v_part.store_id;

  IF v_owner IS DISTINCT FROM v_user THEN
    RAISE EXCEPTION 'این چک متعلق به فروشگاه شما نیست';
  END IF;
  IF v_part.status <> 'due' THEN
    RAISE EXCEPTION 'فقط چک تأییدشده و سررسیدنشده قابل تعیین نتیجه است';
  END IF;

  IF p_new_status = 'cleared' THEN
    UPDATE public.order_cheques
    SET status='cleared', cleared_at=now(), review_note=v_note, updated_at=now()
    WHERE payment_part_id=v_part.id AND status IN ('accepted','due');

    UPDATE public.order_payment_parts
    SET status='settled',
        approved_by=coalesce(approved_by,v_user),
        approved_at=coalesce(approved_at,now()),
        review_note=v_note,
        updated_at=now()
    WHERE id=v_part.id;
  ELSE
    UPDATE public.order_cheques
    SET status='bounced', bounced_at=now(), review_note=v_note, updated_at=now()
    WHERE payment_part_id=v_part.id AND status IN ('accepted','due');

    UPDATE public.order_payment_parts
    SET status='rejected', review_note=v_note, updated_at=now()
    WHERE id=v_part.id;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.order_payment_parts
    WHERE order_id=v_part.order_id AND status='rejected'
  ) THEN
    v_new_payment_status := 'rejected';
  ELSIF NOT EXISTS (
    SELECT 1 FROM public.order_payment_parts
    WHERE order_id=v_part.order_id AND status NOT IN ('approved','settled')
  ) THEN
    v_new_payment_status := 'paid';
  ELSE
    v_new_payment_status := 'submitted';
  END IF;

  UPDATE public.orders
  SET payment_status=v_new_payment_status, updated_at=now()
  WHERE id=v_part.order_id;

  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.upsert_store_credit_account_v1(
  p_store_id uuid,
  p_customer_name text,
  p_customer_phone text,
  p_credit_limit numeric,
  p_credit_due_days integer DEFAULT 30,
  p_is_active boolean DEFAULT false
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_user uuid := auth.uid();
  v_owner uuid;
  v_phone text;
  v_id uuid;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'ورود فروشنده الزامی است';
  END IF;
  v_phone := public.normalize_iran_phone(p_customer_phone);
  IF p_store_id IS NULL OR length(trim(coalesce(p_customer_name,''))) < 2
     OR length(v_phone) < 10
     OR p_credit_limit IS NULL OR p_credit_limit < 0
     OR p_credit_limit <> trunc(p_credit_limit)
     OR p_credit_due_days IS NULL OR p_credit_due_days NOT BETWEEN 1 AND 365
     OR p_is_active IS NULL THEN
    RAISE EXCEPTION 'اطلاعات حساب اعتباری معتبر نیست';
  END IF;

  SELECT owner_id INTO v_owner
  FROM public.stores
  WHERE id=p_store_id;
  IF NOT FOUND OR v_owner IS DISTINCT FROM v_user THEN
    RAISE EXCEPTION 'این فروشگاه متعلق به شما نیست';
  END IF;

  INSERT INTO public.store_credit_accounts(
    store_id, customer_name, customer_phone, credit_limit,
    credit_due_days, is_active, approved_by, updated_at
  )
  VALUES (
    p_store_id, trim(p_customer_name), v_phone, p_credit_limit,
    p_credit_due_days, p_is_active, v_user, now()
  )
  ON CONFLICT (store_id, customer_phone) DO UPDATE
  SET customer_name=EXCLUDED.customer_name,
      credit_limit=EXCLUDED.credit_limit,
      credit_due_days=EXCLUDED.credit_due_days,
      is_active=EXCLUDED.is_active,
      approved_by=v_user,
      updated_at=now()
  RETURNING id INTO v_id;

  RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.record_store_credit_repayment_v1(
  p_account_id uuid,
  p_amount numeric,
  p_request_id uuid,
  p_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_user uuid := auth.uid();
  v_account record;
  v_owner uuid;
  v_balance numeric;
  v_existing record;
  v_repayment_ledger_id uuid;
  v_remaining numeric;
  v_alloc numeric;
  v_charge record;
  v_note text := nullif(trim(coalesce(p_note,'')), '');
BEGIN
  IF v_user IS NULL OR p_account_id IS NULL OR p_request_id IS NULL
     OR p_amount IS NULL OR p_amount <= 0 OR p_amount <> trunc(p_amount) THEN
    RAISE EXCEPTION 'اطلاعات تسویه اعتبار معتبر نیست';
  END IF;

  SELECT a.* INTO v_account
  FROM public.store_credit_accounts AS a
  WHERE a.id=p_account_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'حساب اعتباری پیدا نشد';
  END IF;

  SELECT owner_id INTO v_owner FROM public.stores WHERE id=v_account.store_id;
  IF v_owner IS DISTINCT FROM v_user THEN
    RAISE EXCEPTION 'این حساب متعلق به فروشگاه شما نیست';
  END IF;

  SELECT coalesce(sum(CASE WHEN direction='debit' THEN amount ELSE -amount END),0)
  INTO v_balance
  FROM public.store_credit_ledger
  WHERE account_id=v_account.id;

  SELECT amount, entry_type, direction
  INTO v_existing
  FROM public.store_credit_ledger
  WHERE account_id=v_account.id AND idempotency_key=p_request_id;

  IF FOUND THEN
    IF v_existing.amount <> p_amount OR v_existing.entry_type <> 'repayment'
       OR v_existing.direction <> 'credit' THEN
      RAISE EXCEPTION 'شناسه تسویه قبلاً با اطلاعات دیگری استفاده شده است';
    END IF;
    RETURN jsonb_build_object('success',true,'balance',v_balance);
  END IF;

  IF p_amount > v_balance THEN
    RAISE EXCEPTION 'مبلغ دریافتی از مانده بدهی بیشتر است';
  END IF;

  INSERT INTO public.store_credit_ledger(
    account_id, store_id, entry_type, amount, direction,
    idempotency_key, created_by, note
  )
  VALUES (
    v_account.id, v_account.store_id, 'repayment', p_amount, 'credit',
    p_request_id, v_user, v_note
  )
  RETURNING id INTO v_repayment_ledger_id;

  v_remaining := p_amount;
  FOR v_charge IN
    SELECT
      l.id,
      l.order_id,
      l.amount,
      l.amount - coalesce((
        SELECT sum(a.amount)
        FROM public.store_credit_repayment_allocations AS a
        WHERE a.charge_ledger_id=l.id
      ),0) AS outstanding
    FROM public.store_credit_ledger AS l
    WHERE l.account_id=v_account.id
      AND l.entry_type='charge'
      AND NOT EXISTS (
        SELECT 1 FROM public.store_credit_ledger AS reversal
        WHERE reversal.reference_entry_id=l.id
          AND reversal.entry_type='reversal'
          AND reversal.direction='credit'
      )
    ORDER BY l.created_at,l.id
    FOR UPDATE
  LOOP
    EXIT WHEN v_remaining<=0;
    IF v_charge.outstanding>0 THEN
      v_alloc := least(v_remaining,v_charge.outstanding);
      INSERT INTO public.store_credit_repayment_allocations(
        repayment_ledger_id,charge_ledger_id,account_id,order_id,amount
      )
      VALUES (
        v_repayment_ledger_id,v_charge.id,v_account.id,v_charge.order_id,v_alloc
      );
      v_remaining := v_remaining-v_alloc;
    END IF;
  END LOOP;

  IF v_remaining>0 THEN
    RAISE EXCEPTION 'تخصیص بازپرداخت به بدهی‌های مشتری ناموفق بود';
  END IF;

  RETURN jsonb_build_object('success',true,'balance',v_balance-p_amount);
END;
$function$;

CREATE OR REPLACE FUNCTION public.release_store_credit_on_order_cancel()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
BEGIN
  IF NEW.order_status='cancelled' AND OLD.order_status IS DISTINCT FROM 'cancelled' THEN
    UPDATE public.store_credit_reservations
    SET status='released'
    WHERE order_id=NEW.id AND status='active';

    UPDATE public.order_cheques
    SET status='cancelled', review_note=coalesce(review_note,'سفارش لغو شد'), updated_at=now()
    WHERE payment_part_id IN (
      SELECT id FROM public.order_payment_parts
      WHERE order_id=NEW.id AND method='cheque'
    )
    AND status IN ('submitted','accepted','due');

    UPDATE public.order_payment_receipts
    SET status='rejected',
        reviewed_at=now(),
        review_note=coalesce(review_note,'سفارش لغو شد')
    WHERE order_id=NEW.id AND status='pending';

    UPDATE public.order_payment_parts
    SET status='cancelled',
        review_note=coalesce(review_note,'سفارش لغو شد'),
        updated_at=now()
    WHERE order_id=NEW.id
      AND status IN ('pending','submitted','due');

    -- Reverse every credit charge for the cancelled order.
    INSERT INTO public.store_credit_ledger(
      account_id, store_id, order_id, payment_part_id,
      entry_type, amount, direction, idempotency_key,
      reference_entry_id, created_by, note
    )
    SELECT
      l.account_id, l.store_id, l.order_id, l.payment_part_id,
      'reversal', l.amount, 'credit',
      (
        substr(pg_catalog.md5('cancel-charge:'||l.id::text),1,8)||'-'||
        substr(pg_catalog.md5('cancel-charge:'||l.id::text),9,4)||'-'||
        substr(pg_catalog.md5('cancel-charge:'||l.id::text),13,4)||'-'||
        substr(pg_catalog.md5('cancel-charge:'||l.id::text),17,4)||'-'||
        substr(pg_catalog.md5('cancel-charge:'||l.id::text),21,12)
      )::uuid,
      l.id, null, 'برگشت بدهی اعتبار به دلیل لغو سفارش'
    FROM public.store_credit_ledger AS l
    WHERE l.order_id=NEW.id
      AND l.entry_type='charge'
      AND NOT EXISTS (
        SELECT 1 FROM public.store_credit_ledger AS reversal
        WHERE reversal.reference_entry_id=l.id
          AND reversal.entry_type='reversal'
          AND reversal.direction='credit'
      );

    -- Reverse repayments allocated to this order as well, so cancellation
    -- does not leave an artificial customer credit or debt behind.
    INSERT INTO public.store_credit_ledger(
      account_id, store_id, order_id,
      entry_type, amount, direction, idempotency_key,
      reference_entry_id, created_by, note
    )
    SELECT
      a.account_id, rep.store_id, NEW.id,
      'reversal', sum(a.amount), 'debit',
      (
        substr(pg_catalog.md5('cancel-repayment:'||rep.id::text||':'||NEW.id::text),1,8)||'-'||
        substr(pg_catalog.md5('cancel-repayment:'||rep.id::text||':'||NEW.id::text),9,4)||'-'||
        substr(pg_catalog.md5('cancel-repayment:'||rep.id::text||':'||NEW.id::text),13,4)||'-'||
        substr(pg_catalog.md5('cancel-repayment:'||rep.id::text||':'||NEW.id::text),17,4)||'-'||
        substr(pg_catalog.md5('cancel-repayment:'||rep.id::text||':'||NEW.id::text),21,12)
      )::uuid,
      rep.id, null, 'برگشت بازپرداخت مرتبط با سفارش لغوشده'
    FROM public.store_credit_repayment_allocations AS a
    JOIN public.store_credit_ledger AS rep ON rep.id=a.repayment_ledger_id
    WHERE a.order_id=NEW.id
    GROUP BY a.account_id,rep.store_id,rep.id
    HAVING sum(a.amount)>0
      AND NOT EXISTS (
        SELECT 1 FROM public.store_credit_ledger AS reversal
        WHERE reversal.reference_entry_id=rep.id
          AND reversal.order_id=NEW.id
          AND reversal.entry_type='reversal'
          AND reversal.direction='debit'
      );

    UPDATE public.order_payment_parts
    SET status='cancelled',
        review_note=coalesce(review_note,'سفارش لغو شد'),
        updated_at=now()
    WHERE order_id=NEW.id
      AND method='store_credit'
      AND status IN ('approved','settled');

    UPDATE public.orders
    SET payment_status='rejected', updated_at=now()
    WHERE id=NEW.id;
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_release_store_credit_on_order_cancel ON public.orders;
CREATE TRIGGER trg_release_store_credit_on_order_cancel
AFTER UPDATE OF order_status ON public.orders
FOR EACH ROW
EXECUTE FUNCTION public.release_store_credit_on_order_cancel();

CREATE OR REPLACE FUNCTION public.get_store_credit_balances_v1(
  p_store_id uuid
)
RETURNS TABLE (
  account_id uuid,
  balance numeric,
  overdue numeric,
  reserved numeric,
  available numeric
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_owner uuid;
  v_user uuid := auth.uid();
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'ورود فروشنده الزامی است';
  END IF;
  SELECT s.owner_id INTO v_owner FROM public.stores AS s WHERE s.id=p_store_id;
  IF NOT FOUND OR v_owner IS DISTINCT FROM v_user THEN
    RAISE EXCEPTION 'این فروشگاه متعلق به شما نیست';
  END IF;

  RETURN QUERY
  SELECT
    a.id,
    coalesce(l.balance,0),
    greatest(0,coalesce(l.overdue_gross,0)-coalesce(l.credits,0)),
    coalesce(r.reserved,0),
    greatest(0,a.credit_limit-coalesce(l.balance,0)-coalesce(r.reserved,0))
  FROM public.store_credit_accounts AS a
  LEFT JOIN LATERAL (
    SELECT
      coalesce(sum(CASE WHEN x.direction='debit' THEN x.amount ELSE -x.amount END),0) AS balance,
      coalesce(sum(x.amount) FILTER (WHERE x.direction='debit' AND x.due_date IS NOT NULL AND x.due_date<current_date),0) AS overdue_gross,
      coalesce(sum(x.amount) FILTER (WHERE x.direction='credit'),0) AS credits
    FROM public.store_credit_ledger AS x
    WHERE x.account_id=a.id
  ) AS l ON true
  LEFT JOIN LATERAL (
    SELECT coalesce(sum(x.amount),0) AS reserved
    FROM public.store_credit_reservations AS x
    WHERE x.account_id=a.id AND x.status='active' AND x.expires_at>now()
  ) AS r ON true
  WHERE a.store_id=p_store_id
  ORDER BY a.customer_name;
END;
$function$;

REVOKE ALL ON FUNCTION public.create_guest_payment_parts_v2(uuid,text,uuid,jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.submit_guest_transfer_receipt_v1(uuid,text,uuid,uuid,text,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.review_order_payment_part_v1(uuid,text,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.mark_order_cheque_status_v1(uuid,text,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.upsert_store_credit_account_v1(uuid,text,text,numeric,integer,boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.record_store_credit_repayment_v1(uuid,numeric,uuid,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_store_credit_balances_v1(uuid) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.create_guest_payment_parts_v2(uuid,text,uuid,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.submit_guest_transfer_receipt_v1(uuid,text,uuid,uuid,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.review_order_payment_part_v1(uuid,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.mark_order_cheque_status_v1(uuid,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.upsert_store_credit_account_v1(uuid,text,text,numeric,integer,boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.record_store_credit_repayment_v1(uuid,numeric,uuid,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_store_credit_balances_v1(uuid) TO authenticated;

      )
  ) THEN
    RAISE EXCEPTION 'شناسه صیادی یا تاریخ سررسید چک معتبر نیست';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_parts) AS e(value)
    WHERE e.value->>'method' = 'cheque'
      AND (e.value->>'due_date')::date < current_date
  ) THEN
    RAISE EXCEPTION 'تاریخ سررسید چک نمی‌تواند در گذشته باشد';
  END IF;

  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_parts) AS e(value)
    WHERE e.value->>'method' = 'transfer'
  ) AND v_store.accepts_cash IS NOT TRUE THEN
    RAISE EXCEPTION 'پرداخت کارت‌به‌کارت توسط فروشگاه فعال نیست';
  END IF;

  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_parts) AS e(value)
    WHERE e.value->>'method' = 'cheque'
  ) AND v_store.accepts_cheque IS NOT TRUE THEN
    RAISE EXCEPTION 'پرداخت با چک توسط فروشگاه فعال نیست';
  END IF;

  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_parts) AS e(value)
    WHERE e.value->>'method' = 'store_credit'
  ) AND v_store.accepts_credit IS NOT TRUE THEN
    RAISE EXCEPTION 'خرید اعتباری توسط فروشگاه فعال نیست';
  END IF;

  SELECT sum((e.value->>'amount')::numeric)
  INTO v_sum
  FROM jsonb_array_elements(p_parts) AS e(value);

  IF v_sum <> v_order.final_amount THEN
    RAISE EXCEPTION 'مجموع اجزای پرداخت باید دقیقاً برابر مبلغ نهایی سفارش باشد';
  END IF;

  SELECT jsonb_build_object(
    'parts',
    jsonb_agg(
      jsonb_build_object(
        'method', e.value->>'method',
        'amount', (e.value->>'amount')::numeric,
        'sayad_id', nullif(trim(coalesce(e.value->>'sayad_id','')), ''),
        'due_date', nullif(trim(coalesce(e.value->>'due_date','')), ''),
        'issuer_name', nullif(trim(coalesce(e.value->>'issuer_name','')), '')
      )
      ORDER BY e.value->>'method'
    )
  )
  INTO v_payload
  FROM jsonb_array_elements(p_parts) AS e(value);

  INSERT INTO public.guest_payment_requests(order_id, request_id, payload)
  VALUES (v_order.id, p_request_id, v_payload)
  ON CONFLICT (order_id, request_id) DO NOTHING;

  SELECT r.payload, r.result
  INTO v_existing
  FROM public.guest_payment_requests AS r
  WHERE r.order_id = v_order.id AND r.request_id = p_request_id
  FOR UPDATE;

  IF v_existing.payload IS DISTINCT FROM v_payload THEN
    RAISE EXCEPTION 'شناسه درخواست پرداخت قبلاً با اطلاعات دیگری استفاده شده است';
  END IF;
  IF v_existing.result IS NOT NULL THEN
    RETURN v_existing.result;
  END IF;

  PERFORM public.release_expired_store_credit_reservations();

  IF EXISTS (
    SELECT 1 FROM public.order_payment_parts
    WHERE order_id = v_order.id
      AND status IN ('pending','submitted','approved','due','settled')
  ) THEN
    RAISE EXCEPTION 'برای این سفارش اجزای پرداخت فعال یا تأییدشده وجود دارد';
  END IF;

  UPDATE public.order_payment_parts
  SET status='cancelled',
      review_note=coalesce(review_note,'درخواست پرداخت جدید مشتری'),
      updated_at=now()
  WHERE order_id=v_order.id AND status='rejected';

  FOR v_part IN
    SELECT e.value
    FROM jsonb_array_elements(p_parts) AS e(value)
    ORDER BY e.value->>'method'
  LOOP
    v_method := v_part.value->>'method';
    v_amount := (v_part.value->>'amount')::numeric;
    v_key_hash := pg_catalog.md5(p_request_id::text || ':' || v_method);
    v_part_key := (
      substr(v_key_hash,1,8)||'-'||substr(v_key_hash,9,4)||'-'||
      substr(v_key_hash,13,4)||'-'||substr(v_key_hash,17,4)||'-'||
      substr(v_key_hash,21,12)
    )::uuid;

    INSERT INTO public.order_payment_parts(
      order_id, store_id, method, amount, status, idempotency_key
    )
    VALUES (
      v_order.id, v_order.store_id, v_method, v_amount, 'pending', v_part_key
    )
    ON CONFLICT (order_id, idempotency_key) DO NOTHING
    RETURNING id INTO v_part_id;

    IF v_part_id IS NULL THEN
      SELECT p.id INTO v_part_id
      FROM public.order_payment_parts AS p
      WHERE p.order_id = v_order.id AND p.idempotency_key = v_part_key
      FOR UPDATE;
    END IF;

    IF v_method = 'cheque' THEN
      INSERT INTO public.order_cheques(
        payment_part_id, sayad_id, due_date, issuer_name, status
      )
      VALUES (
        v_part_id,
        trim(v_part.value->>'sayad_id'),
        (v_part.value->>'due_date')::date,
        nullif(trim(coalesce(v_part.value->>'issuer_name','')), ''),
        'submitted'
      )
      ON CONFLICT (payment_part_id) DO NOTHING;
    ELSIF v_method = 'store_credit' THEN
      SELECT a.*
      INTO v_account
      FROM public.store_credit_accounts AS a
      WHERE a.store_id = v_order.store_id
        AND public.normalize_iran_phone(a.customer_phone) = v_phone
      FOR UPDATE;

      IF NOT FOUND OR v_account.is_active IS NOT TRUE THEN
        RAISE EXCEPTION 'حساب اعتباری فعال برای این شماره موبایل پیدا نشد';
      END IF;

      SELECT
        coalesce(sum(CASE WHEN l.direction='debit' THEN l.amount ELSE -l.amount END),0),
        coalesce(sum(l.amount) FILTER (WHERE l.direction='debit' AND l.due_date IS NOT NULL AND l.due_date < current_date),0),
        coalesce(sum(l.amount) FILTER (WHERE l.direction='credit'),0)
      INTO v_balance, v_overdue_gross, v_credits
      FROM public.store_credit_ledger AS l
      WHERE l.account_id = v_account.id;

      v_overdue := greatest(0, coalesce(v_overdue_gross,0)-coalesce(v_credits,0));

      IF v_overdue > 0 THEN
        RAISE EXCEPTION 'به دلیل بدهی سررسیدگذشته، خرید اعتباری جدید امکان‌پذیر نیست';
      END IF;

      SELECT coalesce(sum(r.amount),0)
      INTO v_reserved
      FROM public.store_credit_reservations AS r
      WHERE r.account_id = v_account.id
        AND r.status = 'active'
        AND r.expires_at > now();

      v_available := v_account.credit_limit - coalesce(v_balance,0) - coalesce(v_reserved,0);
      IF v_available < v_amount THEN
        RAISE EXCEPTION 'مانده اعتبار برای این سفارش کافی نیست';
      END IF;

      INSERT INTO public.store_credit_reservations(
        payment_part_id, account_id, store_id, order_id,
        amount, status, idempotency_key, expires_at
      )
      VALUES (
        v_part_id, v_account.id, v_order.store_id, v_order.id,
        v_amount, 'active', v_part_key, now()+interval '24 hours'
      )
      ON CONFLICT (payment_part_id) DO NOTHING;
    END IF;

    v_result := v_result || jsonb_build_array(
      jsonb_build_object(
        'payment_part_id', v_part_id,
        'method', v_method,
        'amount', v_amount,
        'status', 'pending'
      )
    );
  END LOOP;

  v_final_result := jsonb_build_object(
    'order_id', v_order.id,
    'tracking_token', p_tracking_token,
    'final_amount', v_order.final_amount,
    'parts', v_result
  );

  UPDATE public.guest_payment_requests
  SET result = v_final_result
  WHERE order_id = v_order.id AND request_id = p_request_id;

  UPDATE public.orders
  SET payment_status = 'submitted',
      updated_at = now()
  WHERE id = v_order.id;

  RETURN v_final_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.submit_guest_transfer_receipt_v1(
  p_tracking_token uuid,
  p_phone text,
  p_payment_part_id uuid,
  p_request_id uuid,
  p_content_type text,
  p_receipt_path text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_order record;
  v_part record;
  v_phone text;
  v_extension text;
  v_expected_path text;
  v_receipt_id uuid;
  v_existing_receipt record;
BEGIN
  IF p_tracking_token IS NULL OR p_payment_part_id IS NULL OR p_request_id IS NULL
     OR p_content_type IS NULL
     OR p_content_type NOT IN ('image/jpeg','image/png','image/webp') THEN
    RAISE EXCEPTION 'اطلاعات رسید معتبر نیست';
  END IF;

  v_phone := public.normalize_iran_phone(p_phone);

  SELECT o.id, o.store_id, o.customer_phone, o.order_status
  INTO v_order
  FROM public.orders AS o
  WHERE o.tracking_token = p_tracking_token
  FOR UPDATE;

  IF NOT FOUND OR public.normalize_iran_phone(v_order.customer_phone) <> v_phone THEN
    RAISE EXCEPTION 'سفارش پیدا نشد یا اطلاعات مشتری مطابقت ندارد';
  END IF;
  IF v_order.order_status = 'cancelled' THEN
    RAISE EXCEPTION 'سفارش لغو شده و قابل پرداخت نیست';
  END IF;

  SELECT p.id, p.order_id, p.store_id, p.method, p.amount, p.status
  INTO v_part
  FROM public.order_payment_parts AS p
  WHERE p.id = p_payment_part_id
    AND p.order_id = v_order.id
    AND p.store_id = v_order.store_id
  FOR UPDATE;

  IF NOT FOUND OR v_part.method <> 'transfer'
     OR v_part.status NOT IN ('pending','submitted') THEN
    RAISE EXCEPTION 'جزء پرداخت کارت‌به‌کارت معتبر نیست';
  END IF;

  v_extension := CASE p_content_type
    WHEN 'image/jpeg' THEN 'jpg'
    WHEN 'image/png' THEN 'png'
    ELSE 'webp'
  END;
  v_expected_path := 'orders/'||v_order.id::text||'/payments/'||
    v_part.id::text||'/'||p_request_id::text||'.'||v_extension;

  IF p_receipt_path IS DISTINCT FROM v_expected_path THEN
    RAISE EXCEPTION 'مسیر رسید با مجوز بارگذاری مطابقت ندارد';
  END IF;

  SELECT r.id, r.receipt_storage_path
  INTO v_existing_receipt
  FROM public.order_payment_receipts AS r
  WHERE r.payment_part_id = v_part.id
    AND r.status = 'pending'
  ORDER BY r.submitted_at DESC
  LIMIT 1
  FOR UPDATE;

  IF FOUND THEN
    IF v_existing_receipt.receipt_storage_path = v_expected_path THEN
      RETURN jsonb_build_object(
        'receipt_id', v_existing_receipt.id,
        'payment_part_id', v_part.id,
        'status', 'pending'
      );
    END IF;
    RAISE EXCEPTION 'برای این جزء پرداخت یک رسید در انتظار بررسی وجود دارد';
  END IF;

  INSERT INTO public.order_payment_receipts(
    order_id, amount, receipt_storage_path, status, payment_part_id
  )
  VALUES (
    v_order.id, v_part.amount, v_expected_path, 'pending', v_part.id
  )
  ON CONFLICT (receipt_storage_path) DO NOTHING
  RETURNING id INTO v_receipt_id;

  IF v_receipt_id IS NULL THEN
    SELECT r.id INTO v_receipt_id
    FROM public.order_payment_receipts AS r
    WHERE r.receipt_storage_path = v_expected_path
      AND r.order_id = v_order.id
      AND r.payment_part_id = v_part.id;
  END IF;

  IF v_receipt_id IS NULL THEN
    RAISE EXCEPTION 'ثبت اطلاعات رسید ناموفق بود';
  END IF;

  UPDATE public.order_payment_parts
  SET status = 'submitted', updated_at = now()
  WHERE id = v_part.id AND status IN ('pending','submitted');

  UPDATE public.orders
  SET payment_status = 'submitted', updated_at = now()
  WHERE id = v_order.id;

  RETURN jsonb_build_object(
    'receipt_id', v_receipt_id,
    'payment_part_id', v_part.id,
    'status', 'pending'
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.review_order_payment_part_v1(
  p_payment_part_id uuid,
  p_decision text,
  p_review_note text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_user uuid := auth.uid();
  v_part record;
  v_owner uuid;
  v_order_status text;
  v_reservation record;
  v_account record;
  v_balance numeric;
  v_overdue_gross numeric;
  v_credits numeric;
  v_overdue numeric;
  v_reserved numeric;
  v_new_payment_status text;
  v_note text := nullif(trim(coalesce(p_review_note,'')), '');
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'ورود فروشنده الزامی است';
  END IF;
  IF p_decision NOT IN ('approve','reject') THEN
    RAISE EXCEPTION 'تصمیم بررسی معتبر نیست';
  END IF;

  SELECT p.* INTO v_part
  FROM public.order_payment_parts AS p
  WHERE p.id = p_payment_part_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'جزء پرداخت پیدا نشد';
  END IF;

  SELECT s.owner_id, o.order_status
  INTO v_owner, v_order_status
  FROM public.stores AS s
  JOIN public.orders AS o ON o.store_id = s.id
  WHERE s.id = v_part.store_id AND o.id = v_part.order_id
  FOR UPDATE OF o;

  IF NOT FOUND OR v_owner IS DISTINCT FROM v_user THEN
    RAISE EXCEPTION 'این پرداخت متعلق به فروشگاه شما نیست';
  END IF;
  IF v_order_status = 'cancelled' THEN
    RAISE EXCEPTION 'سفارش لغو شده است';
  END IF;
  IF v_part.status NOT IN ('pending','submitted') THEN
    RAISE EXCEPTION 'این جزء پرداخت قبلاً بررسی یا نهایی شده است';
  END IF;

  IF v_part.method = 'transfer' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.order_payment_receipts r
      WHERE r.payment_part_id = v_part.id AND r.status = 'pending'
      FOR UPDATE
    ) THEN
      RAISE EXCEPTION 'رسید در انتظار بررسی برای این پرداخت وجود ندارد';
    END IF;

    UPDATE public.order_payment_receipts
    SET status = CASE WHEN p_decision='approve' THEN 'approved' ELSE 'rejected' END,
        reviewed_at = now(),
        reviewed_by = v_user,
        review_note = v_note
    WHERE payment_part_id = v_part.id
      AND status = 'pending';

    UPDATE public.order_payment_parts
    SET status = CASE WHEN p_decision='approve' THEN 'approved' ELSE 'rejected' END,
        approved_by = CASE WHEN p_decision='approve' THEN v_user ELSE NULL END,
        approved_at = CASE WHEN p_decision='approve' THEN now() ELSE NULL END,
        review_note = v_note,
        updated_at = now()
    WHERE id = v_part.id;

  ELSIF v_part.method = 'cheque' THEN
    IF p_decision = 'approve' THEN
      UPDATE public.order_cheques
      SET status = 'accepted',
          accepted_by = v_user,
          accepted_at = now(),
          review_note = v_note,
          updated_at = now()
      WHERE payment_part_id = v_part.id
        AND status = 'submitted';
      IF NOT FOUND THEN
        RAISE EXCEPTION 'چک در انتظار بررسی پیدا نشد';
      END IF;

      UPDATE public.order_payment_parts
      SET status = 'due',
          review_note = v_note,
          updated_at = now()
      WHERE id = v_part.id;
    ELSE
      UPDATE public.order_cheques
      SET status = 'rejected',
          review_note = v_note,
          updated_at = now()
      WHERE payment_part_id = v_part.id
        AND status = 'submitted';
      IF NOT FOUND THEN
        RAISE EXCEPTION 'چک در انتظار بررسی پیدا نشد';
      END IF;

      UPDATE public.order_payment_parts
      SET status = 'rejected',
          review_note = v_note,
          updated_at = now()
      WHERE id = v_part.id;
    END IF;

  ELSIF v_part.method = 'store_credit' THEN
    SELECT r.* INTO v_reservation
    FROM public.store_credit_reservations AS r
    WHERE r.payment_part_id = v_part.id
    FOR UPDATE;

    IF NOT FOUND OR v_reservation.status <> 'active'
       OR v_reservation.expires_at <= now() THEN
      RAISE EXCEPTION 'رزرو اعتبار معتبر نیست یا منقضی شده است';
    END IF;

    IF p_decision = 'approve' THEN
      SELECT a.* INTO v_account
      FROM public.store_credit_accounts AS a
      WHERE a.id = v_reservation.account_id
      FOR UPDATE;

      IF NOT FOUND OR v_account.is_active IS NOT TRUE THEN
        RAISE EXCEPTION 'حساب اعتباری فعال نیست';
      END IF;

      SELECT
        coalesce(sum(CASE WHEN l.direction='debit' THEN l.amount ELSE -l.amount END),0),
        coalesce(sum(l.amount) FILTER (WHERE l.direction='debit' AND l.due_date IS NOT NULL AND l.due_date < current_date),0),
        coalesce(sum(l.amount) FILTER (WHERE l.direction='credit'),0)
      INTO v_balance, v_overdue_gross, v_credits
      FROM public.store_credit_ledger AS l
      WHERE l.account_id = v_account.id;

      v_overdue := greatest(0, coalesce(v_overdue_gross,0)-coalesce(v_credits,0));
      IF v_overdue > 0 THEN
        RAISE EXCEPTION 'مشتری بدهی سررسیدگذشته دارد';
      END IF;

      SELECT coalesce(sum(r.amount),0)
      INTO v_reserved
      FROM public.store_credit_reservations AS r
      WHERE r.account_id = v_account.id
        AND r.status = 'active'
        AND r.expires_at > now();

      IF v_account.credit_limit - coalesce(v_balance,0) - coalesce(v_reserved,0) < 0 THEN
        RAISE EXCEPTION 'سقف اعتبار مشتری کافی نیست';
      END IF;

      INSERT INTO public.store_credit_ledger(
        account_id, store_id, order_id, payment_part_id,
        entry_type, amount, direction, due_date,
        idempotency_key, created_by, note
      )
      VALUES (
        v_account.id, v_reservation.store_id, v_reservation.order_id, v_part.id,
        'charge', v_reservation.amount, 'debit',
        current_date + v_account.credit_due_days,
        v_reservation.id, v_user, 'تأیید خرید اعتباری'
      )
      ON CONFLICT (account_id, idempotency_key) DO NOTHING;

      UPDATE public.store_credit_reservations
      SET status = 'consumed'
      WHERE id = v_reservation.id AND status = 'active';

      UPDATE public.order_payment_parts
      SET status = 'approved',
          approved_by = v_user,
          approved_at = now(),
          review_note = v_note,
          updated_at = now()
      WHERE id = v_part.id;
    ELSE
      UPDATE public.store_credit_reservations
      SET status = 'released'
      WHERE id = v_reservation.id AND status = 'active';

      UPDATE public.order_payment_parts
      SET status = 'rejected',
          review_note = v_note,
          updated_at = now()
      WHERE id = v_part.id;
    END IF;
  ELSE
    RAISE EXCEPTION 'روش پرداخت پشتیبانی نمی‌شود';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.order_payment_parts
    WHERE order_id = v_part.order_id AND status = 'rejected'
  ) THEN
    v_new_payment_status := 'rejected';
  ELSIF NOT EXISTS (
    SELECT 1 FROM public.order_payment_parts
    WHERE order_id = v_part.order_id AND status NOT IN ('approved','settled')
  ) THEN
    v_new_payment_status := 'paid';
  ELSE
    v_new_payment_status := 'submitted';
  END IF;

  UPDATE public.orders
  SET payment_status = v_new_payment_status,
      updated_at = now()
  WHERE id = v_part.order_id;

  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.mark_order_cheque_status_v1(
  p_payment_part_id uuid,
  p_new_status text,
  p_review_note text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_user uuid := auth.uid();
  v_part record;
  v_owner uuid;
  v_note text := nullif(trim(coalesce(p_review_note,'')), '');
  v_new_payment_status text;
BEGIN
  IF v_user IS NULL OR p_new_status NOT IN ('cleared','bounced') THEN
    RAISE EXCEPTION 'اطلاعات وضعیت چک معتبر نیست';
  END IF;

  SELECT p.* INTO v_part
  FROM public.order_payment_parts AS p
  WHERE p.id = p_payment_part_id AND p.method = 'cheque'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'جزء پرداخت چک پیدا نشد';
  END IF;

  SELECT s.owner_id INTO v_owner
  FROM public.stores AS s
  WHERE s.id = v_part.store_id;

  IF v_owner IS DISTINCT FROM v_user THEN
    RAISE EXCEPTION 'این چک متعلق به فروشگاه شما نیست';
  END IF;
  IF v_part.status <> 'due' THEN
    RAISE EXCEPTION 'فقط چک تأییدشده و سررسیدنشده قابل تعیین نتیجه است';
  END IF;

  IF p_new_status = 'cleared' THEN
    UPDATE public.order_cheques
    SET status='cleared', cleared_at=now(), review_note=v_note, updated_at=now()
    WHERE payment_part_id=v_part.id AND status IN ('accepted','due');

    UPDATE public.order_payment_parts
    SET status='settled',
        approved_by=coalesce(approved_by,v_user),
        approved_at=coalesce(approved_at,now()),
        review_note=v_note,
        updated_at=now()
    WHERE id=v_part.id;
  ELSE
    UPDATE public.order_cheques
    SET status='bounced', bounced_at=now(), review_note=v_note, updated_at=now()
    WHERE payment_part_id=v_part.id AND status IN ('accepted','due');

    UPDATE public.order_payment_parts
    SET status='rejected', review_note=v_note, updated_at=now()
    WHERE id=v_part.id;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.order_payment_parts
    WHERE order_id=v_part.order_id AND status='rejected'
  ) THEN
    v_new_payment_status := 'rejected';
  ELSIF NOT EXISTS (
    SELECT 1 FROM public.order_payment_parts
    WHERE order_id=v_part.order_id AND status NOT IN ('approved','settled')
  ) THEN
    v_new_payment_status := 'paid';
  ELSE
    v_new_payment_status := 'submitted';
  END IF;

  UPDATE public.orders
  SET payment_status=v_new_payment_status, updated_at=now()
  WHERE id=v_part.order_id;

  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.upsert_store_credit_account_v1(
  p_store_id uuid,
  p_customer_name text,
  p_customer_phone text,
  p_credit_limit numeric,
  p_credit_due_days integer DEFAULT 30,
  p_is_active boolean DEFAULT false
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_user uuid := auth.uid();
  v_owner uuid;
  v_phone text;
  v_id uuid;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'ورود فروشنده الزامی است';
  END IF;
  v_phone := public.normalize_iran_phone(p_customer_phone);
  IF p_store_id IS NULL OR length(trim(coalesce(p_customer_name,''))) < 2
     OR length(v_phone) < 10
     OR p_credit_limit IS NULL OR p_credit_limit < 0
     OR p_credit_limit <> trunc(p_credit_limit)
     OR p_credit_due_days IS NULL OR p_credit_due_days NOT BETWEEN 1 AND 365
     OR p_is_active IS NULL THEN
    RAISE EXCEPTION 'اطلاعات حساب اعتباری معتبر نیست';
  END IF;

  SELECT owner_id INTO v_owner
  FROM public.stores
  WHERE id=p_store_id;
  IF NOT FOUND OR v_owner IS DISTINCT FROM v_user THEN
    RAISE EXCEPTION 'این فروشگاه متعلق به شما نیست';
  END IF;

  INSERT INTO public.store_credit_accounts(
    store_id, customer_name, customer_phone, credit_limit,
    credit_due_days, is_active, approved_by, updated_at
  )
  VALUES (
    p_store_id, trim(p_customer_name), v_phone, p_credit_limit,
    p_credit_due_days, p_is_active, v_user, now()
  )
  ON CONFLICT (store_id, customer_phone) DO UPDATE
  SET customer_name=EXCLUDED.customer_name,
      credit_limit=EXCLUDED.credit_limit,
      credit_due_days=EXCLUDED.credit_due_days,
      is_active=EXCLUDED.is_active,
      approved_by=v_user,
      updated_at=now()
  RETURNING id INTO v_id;

  RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.record_store_credit_repayment_v1(
  p_account_id uuid,
  p_amount numeric,
  p_request_id uuid,
  p_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_user uuid := auth.uid();
  v_account record;
  v_owner uuid;
  v_balance numeric;
  v_existing record;
  v_note text := nullif(trim(coalesce(p_note,'')), '');
BEGIN
  IF v_user IS NULL OR p_account_id IS NULL OR p_request_id IS NULL
     OR p_amount IS NULL OR p_amount <= 0 OR p_amount <> trunc(p_amount) THEN
    RAISE EXCEPTION 'اطلاعات تسویه اعتبار معتبر نیست';
  END IF;

  SELECT a.* INTO v_account
  FROM public.store_credit_accounts AS a
  WHERE a.id=p_account_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'حساب اعتباری پیدا نشد';
  END IF;

  SELECT owner_id INTO v_owner FROM public.stores WHERE id=v_account.store_id;
  IF v_owner IS DISTINCT FROM v_user THEN
    RAISE EXCEPTION 'این حساب متعلق به فروشگاه شما نیست';
  END IF;

  SELECT coalesce(sum(CASE WHEN direction='debit' THEN amount ELSE -amount END),0)
  INTO v_balance
  FROM public.store_credit_ledger
  WHERE account_id=v_account.id;

  SELECT amount, entry_type, direction
  INTO v_existing
  FROM public.store_credit_ledger
  WHERE account_id=v_account.id AND idempotency_key=p_request_id;

  IF FOUND THEN
    IF v_existing.amount <> p_amount OR v_existing.entry_type <> 'repayment'
       OR v_existing.direction <> 'credit' THEN
      RAISE EXCEPTION 'شناسه تسویه قبلاً با اطلاعات دیگری استفاده شده است';
    END IF;
    RETURN jsonb_build_object('success',true,'balance',v_balance);
  END IF;

  IF p_amount > v_balance THEN
    RAISE EXCEPTION 'مبلغ دریافتی از مانده بدهی بیشتر است';
  END IF;

  INSERT INTO public.store_credit_ledger(
    account_id, store_id, entry_type, amount, direction,
    idempotency_key, created_by, note
  )
  VALUES (
    v_account.id, v_account.store_id, 'repayment', p_amount, 'credit',
    p_request_id, v_user, v_note
  );

  RETURN jsonb_build_object('success',true,'balance',v_balance-p_amount);
END;
$function$;

CREATE OR REPLACE FUNCTION public.release_store_credit_on_order_cancel()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
BEGIN
  IF NEW.order_status='cancelled' AND OLD.order_status IS DISTINCT FROM 'cancelled' THEN
    UPDATE public.store_credit_reservations
    SET status='released'
    WHERE order_id=NEW.id AND status='active';

    UPDATE public.order_cheques
    SET status='cancelled', review_note=coalesce(review_note,'سفارش لغو شد'), updated_at=now()
    WHERE payment_part_id IN (
      SELECT id FROM public.order_payment_parts
      WHERE order_id=NEW.id AND method='cheque'
    )
    AND status IN ('submitted','accepted','due');

    UPDATE public.order_payment_receipts
    SET status='rejected',
        reviewed_at=now(),
        review_note=coalesce(review_note,'سفارش لغو شد')
    WHERE order_id=NEW.id AND status='pending';

    UPDATE public.order_payment_parts
    SET status='cancelled',
        review_note=coalesce(review_note,'سفارش لغو شد'),
        updated_at=now()
    WHERE order_id=NEW.id
      AND status IN ('pending','submitted','due');

    INSERT INTO public.store_credit_ledger(
      account_id, store_id, order_id, payment_part_id,
      entry_type, amount, direction, idempotency_key,
      reference_entry_id, created_by, note
    )
    SELECT
      l.account_id, l.store_id, l.order_id, l.payment_part_id,
      'reversal', l.amount, 'credit',
      (
        substr(pg_catalog.md5('cancel:'||l.id::text),1,8)||'-'||
        substr(pg_catalog.md5('cancel:'||l.id::text),9,4)||'-'||
        substr(pg_catalog.md5('cancel:'||l.id::text),13,4)||'-'||
        substr(pg_catalog.md5('cancel:'||l.id::text),17,4)||'-'||
        substr(pg_catalog.md5('cancel:'||l.id::text),21,12)
      )::uuid,
      l.id, null, 'برگشت بدهی اعتبار به دلیل لغو سفارش'
    FROM public.store_credit_ledger AS l
    WHERE l.order_id=NEW.id
      AND l.entry_type='charge'
      AND NOT EXISTS (
        SELECT 1 FROM public.store_credit_ledger AS reversal
        WHERE reversal.reference_entry_id=l.id
          AND reversal.entry_type='reversal'
      );

    UPDATE public.order_payment_parts
    SET status='cancelled',
        review_note=coalesce(review_note,'سفارش لغو شد'),
        updated_at=now()
    WHERE order_id=NEW.id
      AND method='store_credit'
      AND status IN ('approved','settled');

    UPDATE public.orders
    SET payment_status='rejected', updated_at=now()
    WHERE id=NEW.id;
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_release_store_credit_on_order_cancel ON public.orders;
CREATE TRIGGER trg_release_store_credit_on_order_cancel
AFTER UPDATE OF order_status ON public.orders
FOR EACH ROW
EXECUTE FUNCTION public.release_store_credit_on_order_cancel();

REVOKE ALL ON FUNCTION public.create_guest_payment_parts_v2(uuid,text,uuid,jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.submit_guest_transfer_receipt_v1(uuid,text,uuid,uuid,text,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.review_order_payment_part_v1(uuid,text,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.mark_order_cheque_status_v1(uuid,text,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.upsert_store_credit_account_v1(uuid,text,text,numeric,integer,boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.record_store_credit_repayment_v1(uuid,numeric,uuid,text) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.create_guest_payment_parts_v2(uuid,text,uuid,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.submit_guest_transfer_receipt_v1(uuid,text,uuid,uuid,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.review_order_payment_part_v1(uuid,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.mark_order_cheque_status_v1(uuid,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.upsert_store_credit_account_v1(uuid,text,text,numeric,integer,boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.record_store_credit_repayment_v1(uuid,numeric,uuid,text) TO authenticated;
