-- Store subscriptions only. Customer subscription codes remain separate.
CREATE TABLE public.store_subscriptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  plan_code text NOT NULL CHECK (plan_code IN ('annual_basic', 'annual_plus')),
  amount numeric(14,0) NOT NULL CHECK (amount >= 0),
  starts_at timestamptz NOT NULL,
  ends_at timestamptz NOT NULL,
  status text NOT NULL CHECK (status IN ('pending', 'active', 'expired', 'cancelled')),
  notes text,
  created_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT store_subscriptions_valid_period CHECK (ends_at > starts_at),
  CONSTRAINT store_subscriptions_notes_length CHECK (notes IS NULL OR length(notes) <= 2000)
);

CREATE INDEX store_subscriptions_store_period_idx
  ON public.store_subscriptions (store_id, starts_at DESC, ends_at DESC);
CREATE INDEX store_subscriptions_expiry_idx
  ON public.store_subscriptions (ends_at)
  WHERE status = 'active';

-- A store may have only one row marked active at a time.
CREATE UNIQUE INDEX store_subscriptions_one_active_per_store_idx
  ON public.store_subscriptions (store_id)
  WHERE status = 'active';

ALTER TABLE public.store_subscriptions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.store_subscriptions FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.management_list_subscriptions()
RETURNS TABLE (
  id uuid,
  store_id uuid,
  store_name text,
  plan_code text,
  amount numeric,
  starts_at timestamptz,
  ends_at timestamptz,
  status text,
  notes text,
  created_at timestamptz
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
  SELECT x.id,
         x.store_id,
         s.name,
         x.plan_code,
         x.amount,
         x.starts_at,
         x.ends_at,
         CASE
           WHEN x.status = 'active' AND x.ends_at <= now() THEN 'expired'
           WHEN x.status = 'active' AND x.starts_at > now() THEN 'pending'
           ELSE x.status
         END,
         x.notes,
         x.created_at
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

  IF p_store_id IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.stores WHERE id = p_store_id) THEN
    RAISE EXCEPTION 'فروشگاه پیدا نشد';
  END IF;

  IF p_plan_code IS NULL
     OR p_plan_code NOT IN ('annual_basic', 'annual_plus')
     OR p_status IS NULL
     OR p_status NOT IN ('pending', 'active', 'expired', 'cancelled')
     OR p_amount IS NULL
     OR p_amount < 0
     OR p_amount <> trunc(p_amount)
     OR p_starts_at IS NULL
     OR p_ends_at IS NULL
     OR p_ends_at <= p_starts_at
     OR length(coalesce(p_notes, '')) > 2000 THEN
    RAISE EXCEPTION 'اطلاعات اشتراک معتبر نیست';
  END IF;

  -- Serialize all subscription changes for this store.
  PERFORM pg_advisory_xact_lock(hashtextextended(p_store_id::text, 742019));

  IF p_status = 'active' THEN
    UPDATE public.store_subscriptions
       SET status = 'expired',
           updated_by = auth.uid(),
           updated_at = now()
     WHERE store_id = p_store_id
       AND status = 'active';
  END IF;

  INSERT INTO public.store_subscriptions (
    store_id, plan_code, amount, starts_at, ends_at, status, notes, created_by
  )
  VALUES (
    p_store_id, p_plan_code, p_amount, p_starts_at, p_ends_at,
    p_status, nullif(trim(p_notes), ''), auth.uid()
  )
  RETURNING id INTO v_id;

  RETURN v_id;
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
  IF p_store_id IS NULL OR auth.uid() IS NULL OR NOT EXISTS (
    SELECT 1
      FROM public.stores
     WHERE id = p_store_id
       AND owner_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'فروشگاه پیدا نشد یا به حساب شما تعلق ندارد';
  END IF;

  RETURN QUERY
  SELECT x.plan_code,
         x.starts_at,
         x.ends_at,
         CASE
           WHEN x.status = 'active' AND x.ends_at <= now() THEN 'expired'
           WHEN x.status = 'active' AND x.starts_at > now() THEN 'pending'
           ELSE x.status
         END,
         greatest(0, ceil(extract(epoch FROM (x.ends_at - now())) / 86400))::integer,
         (x.status = 'active' AND x.starts_at <= now() AND x.ends_at > now())
    FROM public.store_subscriptions AS x
   WHERE x.store_id = p_store_id
   ORDER BY
     CASE
       WHEN x.status = 'active' AND x.starts_at <= now() AND x.ends_at > now() THEN 0
       WHEN x.status = 'pending' AND x.starts_at > now() AND x.ends_at > now() THEN 1
       WHEN x.status = 'active' AND x.starts_at > now() AND x.ends_at > now() THEN 1
       WHEN x.status = 'active' AND x.ends_at <= now() THEN 2
       WHEN x.status = 'expired' THEN 2
       ELSE 3
     END,
     x.created_at DESC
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
    'paid_revenue', (SELECT coalesce(sum(final_amount), 0) FROM public.orders WHERE payment_status = 'paid'),
    'subscriptions_active', (
      SELECT count(*) FROM public.store_subscriptions
       WHERE status = 'active' AND starts_at <= now() AND ends_at > now()
    ),
    'subscriptions_expired', (
      SELECT count(*) FROM public.store_subscriptions
       WHERE status = 'expired' OR (status = 'active' AND ends_at <= now())
    )
  ) INTO v_result;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.management_list_subscriptions() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.management_set_store_subscription(uuid, text, numeric, timestamptz, timestamptz, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.seller_get_store_subscription_v1(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.management_get_overview() FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.management_list_subscriptions() TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_set_store_subscription(uuid, text, numeric, timestamptz, timestamptz, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.seller_get_store_subscription_v1(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_get_overview() TO authenticated;
