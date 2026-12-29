-- DOKANTO marketplace directory: platform-admin controlled global switch.
-- This migration is additive. It is not executed by this change.
ALTER TABLE public.stores
  ADD COLUMN IF NOT EXISTS business_category text NOT NULL DEFAULT 'other';

ALTER TABLE public.stores
  DROP CONSTRAINT IF EXISTS stores_business_category_check;
ALTER TABLE public.stores
  ADD CONSTRAINT stores_business_category_check
  CHECK (business_category IN ('beauty','grocery','clothing','mobile','home','digital','books','health','food','services','other'));

CREATE TABLE IF NOT EXISTS public.platform_marketplace_settings (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton IS TRUE),
  marketplace_enabled boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO public.platform_marketplace_settings(singleton, marketplace_enabled)
VALUES (true, false)
ON CONFLICT (singleton) DO NOTHING;
ALTER TABLE public.platform_marketplace_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.platform_marketplace_settings FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.management_get_marketplace_enabled()
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
DECLARE v_enabled boolean;
BEGIN
  IF (auth.jwt() -> 'app_metadata' ->> 'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  SELECT marketplace_enabled INTO v_enabled
  FROM public.platform_marketplace_settings WHERE singleton IS TRUE;
  RETURN coalesce(v_enabled, false);
END;
$function$;

CREATE OR REPLACE FUNCTION public.management_set_marketplace_enabled(p_enabled boolean)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
BEGIN
  IF (auth.jwt() -> 'app_metadata' ->> 'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  IF p_enabled IS NULL THEN RAISE EXCEPTION 'وضعیت قابلیت معتبر نیست'; END IF;
  INSERT INTO public.platform_marketplace_settings(singleton,marketplace_enabled,updated_at)
  VALUES (true,p_enabled,now())
  ON CONFLICT (singleton) DO UPDATE
  SET marketplace_enabled=EXCLUDED.marketplace_enabled,updated_at=now();
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_public_marketplace_stores(p_exclude_store_id uuid)
RETURNS TABLE (
  id uuid,
  name text,
  description text,
  logo_url text,
  business_category text
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog','public'
AS $function$
  SELECT s.id,s.name,s.description,s.logo_url,s.business_category
  FROM public.stores AS s
  WHERE s.is_active IS TRUE
    AND s.id IS DISTINCT FROM p_exclude_store_id
    AND EXISTS (
      SELECT 1 FROM public.platform_marketplace_settings AS setting
      WHERE setting.singleton IS TRUE AND setting.marketplace_enabled IS TRUE
    )
  ORDER BY s.business_category,s.name;
$function$;

REVOKE ALL ON FUNCTION public.management_get_marketplace_enabled() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.management_set_marketplace_enabled(boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_public_marketplace_stores(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.management_get_marketplace_enabled() TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_set_marketplace_enabled(boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_public_marketplace_stores(uuid) TO anon, authenticated;
