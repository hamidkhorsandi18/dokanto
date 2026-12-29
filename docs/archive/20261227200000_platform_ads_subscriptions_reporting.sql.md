# Archived migration (not auto-applied)

Prepare-only migration. Ads/subscriptions schema was not approved for installation; preserve source outside the auto-run migrations directory.

Original SQL retained verbatim below.

```sql
-- Dokanto platform administration: ads, annual subscriptions and overview reports.
-- DEPENDS ON: 20261227180000_platform_management_and_public_features.sql
-- Prepare only. Do not apply until the pending migrations are reviewed and approved.

CREATE TABLE IF NOT EXISTS public.platform_ads (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  title text NOT NULL CHECK (length(trim(title)) BETWEEN 2 AND 140),
  body text,
  image_url text,
  starts_at timestamptz NOT NULL,
  ends_at timestamptz NOT NULL,
  is_active boolean NOT NULL DEFAULT false,
  created_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT platform_ads_valid_period CHECK (ends_at > starts_at)
);

CREATE TABLE IF NOT EXISTS public.platform_ad_stores (
  ad_id uuid NOT NULL REFERENCES public.platform_ads(id) ON DELETE CASCADE,
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (ad_id, store_id)
);

CREATE INDEX IF NOT EXISTS platform_ads_active_period_idx
  ON public.platform_ads (starts_at, ends_at)
  WHERE is_active IS TRUE;

CREATE INDEX IF NOT EXISTS platform_ad_stores_store_idx
  ON public.platform_ad_stores (store_id, ad_id);

CREATE TABLE IF NOT EXISTS public.platform_ad_events (
  event_id uuid PRIMARY KEY,
  ad_id uuid NOT NULL REFERENCES public.platform_ads(id) ON DELETE CASCADE,
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  event_type text NOT NULL CHECK (event_type IN ('impression','click')),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS platform_ad_events_ad_type_idx
  ON public.platform_ad_events (ad_id, event_type, created_at DESC);

ALTER TABLE public.platform_ad_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.platform_ad_events FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.record_public_ad_event(
  p_ad_id uuid,
  p_store_id uuid,
  p_event_type text,
  p_event_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
BEGIN
  IF p_ad_id IS NULL OR p_store_id IS NULL OR p_event_id IS NULL
     OR p_event_type IS NULL OR p_event_type NOT IN ('impression','click') THEN
    RETURN false;
  END IF;
  IF NOT EXISTS (
    SELECT 1
    FROM public.platform_ads AS a
    JOIN public.platform_ad_stores AS x ON x.ad_id = a.id
    JOIN public.stores AS s ON s.id = x.store_id AND s.is_active IS TRUE
    JOIN public.store_public_features AS f
      ON f.store_id = s.id AND f.ads_enabled IS TRUE
    WHERE a.id = p_ad_id AND s.id = p_store_id
      AND a.is_active IS TRUE AND a.starts_at <= now() AND a.ends_at > now()
  ) THEN
    RETURN false;
  END IF;
  INSERT INTO public.platform_ad_events (event_id, ad_id, store_id, event_type)
  VALUES (p_event_id, p_ad_id, p_store_id, p_event_type)
  ON CONFLICT (event_id) DO NOTHING;
  RETURN FOUND;
END;
$function$;

REVOKE ALL ON FUNCTION public.record_public_ad_event(uuid,uuid,text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_public_ad_event(uuid,uuid,text,uuid) TO anon, authenticated;

ALTER TABLE public.platform_ads ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.platform_ad_stores ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.platform_ads FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.platform_ad_stores FROM PUBLIC, anon, authenticated;

-- Public storefronts can read only active, scheduled ads assigned to that store,
-- and only when central management has enabled ads for that store.
CREATE OR REPLACE VIEW public.public_store_ads AS
SELECT
  x.store_id,
  a.id AS ad_id,
  a.title,
  a.body,
  a.image_url,
  a.starts_at,
  a.ends_at
FROM public.platform_ads AS a
JOIN public.platform_ad_stores AS x ON x.ad_id = a.id
JOIN public.stores AS s ON s.id = x.store_id AND s.is_active IS TRUE
JOIN public.store_public_features AS f
  ON f.store_id = s.id AND f.ads_enabled IS TRUE
WHERE a.is_active IS TRUE
  AND a.starts_at <= now()
  AND a.ends_at > now();

GRANT SELECT ON public.public_store_ads TO anon, authenticated;

CREATE TABLE IF NOT EXISTS public.store_subscriptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  plan_code text NOT NULL CHECK (plan_code IN ('annual_basic','annual_plus')),
  amount numeric(14,0) NOT NULL CHECK (amount >= 0 AND amount = trunc(amount)),
  starts_at timestamptz NOT NULL,
  ends_at timestamptz NOT NULL,
  status text NOT NULL CHECK (status IN ('pending','active','expired','cancelled')),
  notes text,
  created_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT store_subscriptions_valid_period CHECK (ends_at > starts_at)
);

CREATE INDEX IF NOT EXISTS store_subscriptions_store_period_idx
  ON public.store_subscriptions (store_id, starts_at DESC, ends_at DESC);

CREATE INDEX IF NOT EXISTS store_subscriptions_expiry_idx
  ON public.store_subscriptions (ends_at)
  WHERE status = 'active';

ALTER TABLE public.store_subscriptions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.store_subscriptions FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.management_list_ads()
RETURNS TABLE (
  id uuid, title text, body text, image_url text,
  starts_at timestamptz, ends_at timestamptz, is_active boolean,
  store_ids uuid[], impressions bigint, clicks bigint, created_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
BEGIN
  IF (auth.jwt() -> 'app_metadata' ->> 'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  RETURN QUERY
  SELECT a.id, a.title, a.body, a.image_url, a.starts_at, a.ends_at, a.is_active,
         coalesce(array_agg(x.store_id) FILTER (WHERE x.store_id IS NOT NULL), '{}'::uuid[]),
         (SELECT count(*) FROM public.platform_ad_events e WHERE e.ad_id = a.id AND e.event_type = 'impression'),
         (SELECT count(*) FROM public.platform_ad_events e WHERE e.ad_id = a.id AND e.event_type = 'click'),
         a.created_at
  FROM public.platform_ads AS a
  LEFT JOIN public.platform_ad_stores AS x ON x.ad_id = a.id
  GROUP BY a.id
  ORDER BY a.created_at DESC;
END;
$function$;

CREATE OR REPLACE FUNCTION public.management_save_ad(
  p_ad_id uuid,
  p_title text,
  p_body text,
  p_image_url text,
  p_starts_at timestamptz,
  p_ends_at timestamptz,
  p_is_active boolean,
  p_store_ids uuid[]
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_ad_id uuid;
  v_requested integer;
  v_found integer;
BEGIN
  IF (auth.jwt() -> 'app_metadata' ->> 'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  IF nullif(trim(p_title), '') IS NULL OR length(trim(p_title)) > 140
     OR length(coalesce(trim(p_body), '')) > 2000
     OR length(coalesce(trim(p_image_url), '')) > 2048
     OR (nullif(trim(p_image_url), '') IS NOT NULL AND trim(p_image_url) !~* '^https://')
     OR p_starts_at IS NULL OR p_ends_at IS NULL OR p_ends_at <= p_starts_at
     OR p_is_active IS NULL THEN
    RAISE EXCEPTION 'اطلاعات تبلیغ معتبر نیست';
  END IF;
  IF EXISTS (
    SELECT 1 FROM unnest(coalesce(p_store_ids, '{}'::uuid[])) AS selected_store
    WHERE selected_store IS NULL
  ) THEN
    RAISE EXCEPTION 'فهرست فروشگاه‌های تبلیغ معتبر نیست';
  END IF;

  SELECT count(DISTINCT z) INTO v_requested
  FROM unnest(coalesce(p_store_ids, '{}'::uuid[])) AS z;
  SELECT count(*) INTO v_found
  FROM public.stores AS s
  WHERE s.id = ANY(coalesce(p_store_ids, '{}'::uuid[]));
  IF v_requested <> v_found THEN
    RAISE EXCEPTION 'یک یا چند فروشگاه انتخاب‌شده وجود ندارد';
  END IF;

  IF p_ad_id IS NULL THEN
    INSERT INTO public.platform_ads
      (title, body, image_url, starts_at, ends_at, is_active, created_by)
    VALUES
      (trim(p_title), nullif(trim(p_body), ''), nullif(trim(p_image_url), ''),
       p_starts_at, p_ends_at, p_is_active, auth.uid())
    RETURNING id INTO v_ad_id;
  ELSE
    UPDATE public.platform_ads
    SET title = trim(p_title),
        body = nullif(trim(p_body), ''),
        image_url = nullif(trim(p_image_url), ''),
        starts_at = p_starts_at,
        ends_at = p_ends_at,
        is_active = p_is_active,
        updated_at = now()
    WHERE id = p_ad_id
    RETURNING id INTO v_ad_id;
    IF v_ad_id IS NULL THEN
      RAISE EXCEPTION 'تبلیغ پیدا نشد';
    END IF;
  END IF;

  DELETE FROM public.platform_ad_stores WHERE ad_id = v_ad_id;
  INSERT INTO public.platform_ad_stores (ad_id, store_id)
  SELECT v_ad_id, z
  FROM (SELECT DISTINCT unnest(coalesce(p_store_ids, '{}'::uuid[])) AS z) AS selected;
  RETURN v_ad_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.management_list_subscriptions()
RETURNS TABLE (
  id uuid, store_id uuid, store_name text, plan_code text,
  amount numeric, starts_at timestamptz, ends_at timestamptz,
  status text, notes text, created_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
BEGIN
  IF (auth.jwt() -> 'app_metadata' ->> 'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  RETURN QUERY
  SELECT x.id, x.store_id, s.name, x.plan_code, x.amount,
         x.starts_at, x.ends_at,
         CASE WHEN x.status = 'active' AND x.ends_at <= now() THEN 'expired'
              WHEN x.status = 'active' AND x.starts_at > now() THEN 'pending'
              ELSE x.status END,
         x.notes, x.created_at
  FROM public.store_subscriptions AS x
  JOIN public.stores AS s ON s.id = x.store_id
  ORDER BY x.created_at DESC;
END;
$function$;

CREATE OR REPLACE FUNCTION public.management_set_store_subscription(
  p_store_id uuid,
  p_plan_code text,
  p_amount numeric,
  p_starts_at timestamptz,
  p_ends_at timestamptz,
  p_status text,
  p_notes text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_id uuid;
BEGIN
  IF (auth.jwt() -> 'app_metadata' ->> 'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.stores WHERE id = p_store_id) THEN
    RAISE EXCEPTION 'فروشگاه پیدا نشد';
  END IF;
  IF p_plan_code IS NULL OR p_plan_code NOT IN ('annual_basic','annual_plus')
     OR p_status IS NULL OR p_amount IS NULL OR p_amount < 0 OR p_amount <> trunc(p_amount)
     OR p_starts_at IS NULL OR p_ends_at IS NULL OR p_ends_at <= p_starts_at
     OR p_status NOT IN ('pending','active','expired','cancelled') THEN
    RAISE EXCEPTION 'اطلاعات اشتراک معتبر نیست';
  END IF;

  IF p_status = 'active' THEN
    UPDATE public.store_subscriptions
    SET status = 'expired'
    WHERE store_id = p_store_id AND status = 'active';
  END IF;

  INSERT INTO public.store_subscriptions
    (store_id, plan_code, amount, starts_at, ends_at, status, notes, created_by)
  VALUES
    (p_store_id, p_plan_code, p_amount, p_starts_at, p_ends_at,
     p_status, nullif(trim(p_notes), ''), auth.uid())
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.seller_get_sales_report_v1(
  p_store_id uuid,
  p_months integer DEFAULT 6
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_months integer := greatest(1, least(coalesce(p_months, 6), 24));
  v_result jsonb;
BEGIN
  IF p_store_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.stores
    WHERE id = p_store_id AND owner_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'فروشگاه پیدا نشد یا به حساب شما تعلق ندارد';
  END IF;

  SELECT jsonb_build_object(
    'orders_total', (SELECT count(*) FROM public.orders WHERE store_id = p_store_id),
    'orders_pending', (SELECT count(*) FROM public.orders WHERE store_id = p_store_id AND order_status = 'pending'),
    'orders_paid', (SELECT count(*) FROM public.orders WHERE store_id = p_store_id AND payment_status = 'paid'),
    'paid_revenue', (SELECT coalesce(sum(final_amount), 0) FROM public.orders WHERE store_id = p_store_id AND payment_status = 'paid'),
    'low_stock_products', (SELECT count(*) FROM public.products WHERE store_id = p_store_id AND is_active IS TRUE AND stock <= 5),
    'monthly_sales', (
      SELECT coalesce(jsonb_agg(
        jsonb_build_object(
          'month', to_char(m.month_start, 'YYYY-MM'),
          'revenue', coalesce(x.revenue, 0),
          'orders', coalesce(x.orders, 0)
        ) ORDER BY m.month_start
      ), '[]'::jsonb)
      FROM generate_series(
        date_trunc('month', now()) - ((v_months - 1) * interval '1 month'),
        date_trunc('month', now()),
        interval '1 month'
      ) AS m(month_start)
      LEFT JOIN (
        SELECT date_trunc('month', o.created_at) AS month_start,
               sum(o.final_amount) AS revenue,
               count(*) AS orders
        FROM public.orders AS o
        WHERE o.store_id = p_store_id
          AND o.payment_status = 'paid'
          AND o.created_at >= date_trunc('month', now()) - ((v_months - 1) * interval '1 month')
        GROUP BY date_trunc('month', o.created_at)
      ) AS x ON x.month_start = m.month_start
    )
  ) INTO v_result;
  RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.seller_get_finance_capabilities_v1(p_store_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
BEGIN
  IF p_store_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.stores
    WHERE id = p_store_id AND owner_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'فروشگاه پیدا نشد یا به حساب شما تعلق ندارد';
  END IF;

  RETURN jsonb_build_object(
    'balances',
      to_regprocedure('public.get_store_credit_balances_v1(uuid)') IS NOT NULL
      AND has_function_privilege('authenticated','public.get_store_credit_balances_v1(uuid)','EXECUTE'),
    'review_payment',
      to_regprocedure('public.review_order_payment_part_v1(uuid,text,text)') IS NOT NULL
      AND has_function_privilege('authenticated','public.review_order_payment_part_v1(uuid,text,text)','EXECUTE'),
    'cheque_status',
      to_regprocedure('public.mark_order_cheque_status_v1(uuid,text,text)') IS NOT NULL
      AND has_function_privilege('authenticated','public.mark_order_cheque_status_v1(uuid,text,text)','EXECUTE'),
    'credit_account',
      to_regprocedure('public.upsert_store_credit_account_v1(uuid,text,text,numeric,integer,boolean)') IS NOT NULL
      AND has_function_privilege('authenticated','public.upsert_store_credit_account_v1(uuid,text,text,numeric,integer,boolean)','EXECUTE'),
    'credit_repayment',
      to_regprocedure('public.record_store_credit_repayment_v1(uuid,numeric,uuid,text)') IS NOT NULL
      AND has_function_privilege('authenticated','public.record_store_credit_repayment_v1(uuid,numeric,uuid,text)','EXECUTE')
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.seller_get_store_subscription_v1(p_store_id uuid)
RETURNS TABLE (
  plan_code text,
  starts_at timestamptz,
  ends_at timestamptz,
  status text,
  days_remaining integer,
  is_current boolean
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
BEGIN
  IF p_store_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.stores
    WHERE id = p_store_id AND owner_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'فروشگاه پیدا نشد یا به حساب شما تعلق ندارد';
  END IF;

  RETURN QUERY
  SELECT x.plan_code, x.starts_at, x.ends_at,
         CASE WHEN x.status = 'active' AND x.ends_at <= now() THEN 'expired'
              WHEN x.status = 'active' AND x.starts_at > now() THEN 'pending'
              ELSE x.status END,
         greatest(0, ceil(extract(epoch FROM (x.ends_at - now())) / 86400))::integer,
         (x.status = 'active' AND x.starts_at <= now() AND x.ends_at > now())
  FROM public.store_subscriptions AS x
  WHERE x.store_id = p_store_id
  ORDER BY x.created_at DESC
  LIMIT 1;
END;
$function$;

CREATE OR REPLACE FUNCTION public.management_get_overview()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_result jsonb;
BEGIN
  IF (auth.jwt() -> 'app_metadata' ->> 'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;

  SELECT jsonb_build_object(
    'stores_total', (SELECT count(*) FROM public.stores),
    'stores_active', (SELECT count(*) FROM public.stores WHERE is_active IS TRUE),
    'products_total', (SELECT count(*) FROM public.products),
    'orders_total', (SELECT count(*) FROM public.orders),
    'orders_pending', (SELECT count(*) FROM public.orders WHERE order_status = 'pending'),
    'paid_revenue', (SELECT coalesce(sum(final_amount),0) FROM public.orders WHERE payment_status = 'paid'),
    'subscriptions_active', (SELECT count(*) FROM public.store_subscriptions WHERE status = 'active' AND starts_at <= now() AND ends_at > now()),
    'subscriptions_expired', (SELECT count(*) FROM public.store_subscriptions WHERE status = 'expired' OR (status = 'active' AND ends_at <= now()))
  ) INTO v_result;
  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.management_list_ads() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.management_save_ad(uuid,text,text,text,timestamptz,timestamptz,boolean,uuid[]) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.management_list_subscriptions() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.management_set_store_subscription(uuid,text,numeric,timestamptz,timestamptz,text,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.seller_get_sales_report_v1(uuid,integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.seller_get_finance_capabilities_v1(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.seller_get_store_subscription_v1(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.management_get_overview() FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.management_list_ads() TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_save_ad(uuid,text,text,text,timestamptz,timestamptz,boolean,uuid[]) TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_list_subscriptions() TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_set_store_subscription(uuid,text,numeric,timestamptz,timestamptz,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.seller_get_sales_report_v1(uuid,integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.seller_get_finance_capabilities_v1(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.seller_get_store_subscription_v1(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_get_overview() TO authenticated;


-- Order-linked guest complaints, verified by tracking token and the order phone.
CREATE TABLE IF NOT EXISTS public.store_complaints (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  customer_name text NOT NULL,
  customer_phone text NOT NULL,
  message text NOT NULL CHECK (length(trim(message)) BETWEEN 10 AND 2000),
  request_id uuid NOT NULL UNIQUE,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open','in_review','resolved','rejected')),
  admin_note text,
  handled_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS store_complaints_store_status_idx
  ON public.store_complaints (store_id, status, created_at DESC);
CREATE INDEX IF NOT EXISTS store_complaints_order_idx
  ON public.store_complaints (order_id, created_at DESC);

ALTER TABLE public.store_complaints ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.store_complaints FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.submit_guest_order_complaint_v1(
  p_tracking_token uuid,
  p_customer_phone text,
  p_message text,
  p_request_id uuid
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_order record;
  v_existing record;
  v_id uuid;
  v_recent_count integer;
BEGIN
  IF p_tracking_token IS NULL OR p_request_id IS NULL
     OR length(trim(coalesce(p_message,''))) < 10
     OR length(trim(coalesce(p_message,''))) > 2000
     OR length(public.normalize_iran_phone(p_customer_phone)) < 10 THEN
    RAISE EXCEPTION 'اطلاعات ثبت شکایت معتبر نیست';
  END IF;

  SELECT o.id, o.store_id, o.customer_name, o.customer_phone
  INTO v_order
  FROM public.orders AS o
  WHERE o.tracking_token = p_tracking_token;

  IF NOT FOUND
     OR public.normalize_iran_phone(v_order.customer_phone)
        IS DISTINCT FROM public.normalize_iran_phone(p_customer_phone) THEN
    RAISE EXCEPTION 'سفارش با این کد رهگیری و شماره موبایل پیدا نشد';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(v_order.id::text, 0));

  SELECT c.id, c.order_id, c.message
  INTO v_existing
  FROM public.store_complaints AS c
  WHERE c.request_id = p_request_id;

  IF FOUND THEN
    IF v_existing.order_id IS DISTINCT FROM v_order.id
       OR v_existing.message IS DISTINCT FROM trim(p_message) THEN
      RAISE EXCEPTION 'شناسه درخواست قبلاً برای اطلاعات دیگری استفاده شده است';
    END IF;
    RETURN v_existing.id;
  END IF;

  SELECT count(*) INTO v_recent_count
  FROM public.store_complaints AS c
  WHERE c.order_id = v_order.id
    AND c.created_at >= now() - interval '30 days';

  IF v_recent_count >= 3 THEN
    RAISE EXCEPTION 'برای این سفارش در ۳۰ روز گذشته بیش از حد مجاز شکایت ثبت شده است';
  END IF;

  INSERT INTO public.store_complaints
    (store_id, order_id, customer_name, customer_phone, message, request_id)
  VALUES
    (v_order.store_id, v_order.id, v_order.customer_name,
     public.normalize_iran_phone(v_order.customer_phone), trim(p_message), p_request_id)
  ON CONFLICT (request_id) DO NOTHING
  RETURNING id INTO v_id;

  IF FOUND THEN
    RETURN v_id;
  END IF;

  SELECT c.id, c.order_id, c.message
  INTO v_existing
  FROM public.store_complaints AS c
  WHERE c.request_id = p_request_id;

  IF NOT FOUND OR v_existing.order_id IS DISTINCT FROM v_order.id
     OR v_existing.message IS DISTINCT FROM trim(p_message) THEN
    RAISE EXCEPTION 'شناسه درخواست قبلاً برای اطلاعات دیگری استفاده شده است';
  END IF;
  RETURN v_existing.id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.management_list_complaints()
RETURNS TABLE (
  id uuid, store_id uuid, store_name text, order_id uuid,
  customer_name text, customer_phone text, message text,
  status text, admin_note text, created_at timestamptz, updated_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
BEGIN
  IF (auth.jwt() -> 'app_metadata' ->> 'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  RETURN QUERY
  SELECT c.id, c.store_id, s.name, c.order_id, c.customer_name,
         c.customer_phone, c.message, c.status, c.admin_note, c.created_at, c.updated_at
  FROM public.store_complaints AS c
  JOIN public.stores AS s ON s.id = c.store_id
  ORDER BY c.created_at DESC
  LIMIT 500;
END;
$function$;

CREATE OR REPLACE FUNCTION public.management_set_complaint_status(
  p_complaint_id uuid,
  p_status text,
  p_admin_note text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
BEGIN
  IF (auth.jwt() -> 'app_metadata' ->> 'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  IF p_complaint_id IS NULL OR p_status IS NULL
     OR p_status NOT IN ('open','in_review','resolved','rejected')
     OR length(coalesce(trim(p_admin_note),'')) > 1000 THEN
    RAISE EXCEPTION 'وضعیت یا یادداشت شکایت معتبر نیست';
  END IF;
  UPDATE public.store_complaints
  SET status = p_status,
      admin_note = nullif(trim(p_admin_note),''),
      handled_by = auth.uid(),
      updated_at = now()
  WHERE id = p_complaint_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'شکایت پیدا نشد';
  END IF;
  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.submit_guest_order_complaint_v1(uuid,text,text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.submit_guest_order_complaint_v1(uuid,text,text,uuid) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.management_list_complaints() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.management_set_complaint_status(uuid,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.management_list_complaints() TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_set_complaint_status(uuid,text,text) TO authenticated;


-- Central management of store-scoped discount codes.
CREATE OR REPLACE FUNCTION public.management_list_discount_codes()
RETURNS TABLE (
  id uuid, store_id uuid, store_name text, code text,
  discount_type text, discount_value numeric, min_order_amount numeric,
  max_discount_amount numeric, usage_limit integer, usage_count integer,
  starts_at timestamptz, expires_at timestamptz, is_active boolean, created_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
BEGIN
  IF (auth.jwt() -> 'app_metadata' ->> 'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  RETURN QUERY
  SELECT d.id, d.store_id, s.name, d.code, d.discount_type, d.discount_value,
         d.min_order_amount, d.max_discount_amount, d.usage_limit, d.usage_count,
         d.starts_at, d.expires_at, d.is_active, d.created_at
  FROM public.discount_codes AS d
  JOIN public.stores AS s ON s.id = d.store_id
  ORDER BY d.created_at DESC
  LIMIT 500;
END;
$function$;

CREATE OR REPLACE FUNCTION public.management_save_discount_code(
  p_discount_id uuid,
  p_store_id uuid,
  p_code text,
  p_discount_type text,
  p_discount_value numeric,
  p_min_order_amount numeric,
  p_max_discount_amount numeric,
  p_usage_limit integer,
  p_starts_at timestamptz,
  p_expires_at timestamptz,
  p_is_active boolean
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_id uuid;
  v_code text := upper(trim(coalesce(p_code,'')));
BEGIN
  IF (auth.jwt() -> 'app_metadata' ->> 'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  IF p_store_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.stores WHERE id = p_store_id
  ) THEN
    RAISE EXCEPTION 'فروشگاه انتخاب‌شده پیدا نشد';
  END IF;
  IF length(v_code) < 3 OR length(v_code) > 40 OR v_code ~ '[[:space:]]'
     OR p_discount_type IS NULL OR p_discount_type NOT IN ('percent','fixed')
     OR p_discount_value IS NULL OR p_discount_value <= 0
     OR (p_discount_type = 'percent' AND p_discount_value > 100)
     OR p_min_order_amount IS NULL OR p_min_order_amount < 0
     OR (p_max_discount_amount IS NOT NULL AND p_max_discount_amount < 0)
     OR (p_usage_limit IS NOT NULL AND p_usage_limit < 0)
     OR (p_starts_at IS NOT NULL AND p_expires_at IS NOT NULL AND p_expires_at <= p_starts_at)
     OR p_is_active IS NULL THEN
    RAISE EXCEPTION 'اطلاعات کد تخفیف معتبر نیست';
  END IF;

  IF p_discount_id IS NULL THEN
    INSERT INTO public.discount_codes (
      store_id, code, discount_type, discount_value,
      min_order_amount, max_discount_amount, usage_limit,
      starts_at, expires_at, is_active
    ) VALUES (
      p_store_id, v_code, p_discount_type, p_discount_value,
      p_min_order_amount, p_max_discount_amount, p_usage_limit,
      p_starts_at, p_expires_at, p_is_active
    )
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.discount_codes
    SET code = v_code,
        discount_type = p_discount_type,
        discount_value = p_discount_value,
        min_order_amount = p_min_order_amount,
        max_discount_amount = p_max_discount_amount,
        usage_limit = p_usage_limit,
        starts_at = p_starts_at,
        expires_at = p_expires_at,
        is_active = p_is_active
    WHERE id = p_discount_id AND store_id = p_store_id
    RETURNING id INTO v_id;
    IF v_id IS NULL THEN
      RAISE EXCEPTION 'کد تخفیف پیدا نشد یا متعلق به این فروشگاه نیست';
    END IF;
  END IF;
  RETURN v_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.management_list_discount_codes() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.management_save_discount_code(uuid,uuid,text,text,numeric,numeric,numeric,integer,timestamptz,timestamptz,boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.management_list_discount_codes() TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_save_discount_code(uuid,uuid,text,text,numeric,numeric,numeric,integer,timestamptz,timestamptz,boolean) TO authenticated;

```
