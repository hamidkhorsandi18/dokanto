-- Global public store feature switches; legacy per-store rows remain untouched.
CREATE TABLE IF NOT EXISTS public.platform_public_feature_settings (
  singleton boolean NOT NULL DEFAULT true,
  show_phone_button boolean NOT NULL DEFAULT false,
  show_whatsapp_button boolean NOT NULL DEFAULT false,
  ads_enabled boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by uuid,
  CONSTRAINT platform_public_feature_settings_pkey PRIMARY KEY (singleton),
  CONSTRAINT platform_public_feature_settings_singleton_check CHECK (singleton IS TRUE)
);

INSERT INTO public.platform_public_feature_settings (singleton)
VALUES (true)
ON CONFLICT (singleton) DO NOTHING;

ALTER TABLE public.platform_public_feature_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.platform_public_feature_settings FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.management_get_public_feature_settings()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
DECLARE
  v_settings jsonb;
BEGIN
  IF (auth.jwt()->'app_metadata'->>'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;

  SELECT jsonb_build_object(
    'show_phone_button', p.show_phone_button,
    'show_whatsapp_button', p.show_whatsapp_button,
    'ads_enabled', p.ads_enabled
  )
  INTO v_settings
  FROM public.platform_public_feature_settings p
  WHERE p.singleton IS TRUE;

  RETURN COALESCE(v_settings, jsonb_build_object(
    'show_phone_button', false,
    'show_whatsapp_button', false,
    'ads_enabled', false
  ));
END;
$function$;

CREATE OR REPLACE FUNCTION public.management_set_public_feature_settings(
  p_show_phone_button boolean,
  p_show_whatsapp_button boolean,
  p_ads_enabled boolean
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
BEGIN
  IF (auth.jwt()->'app_metadata'->>'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;

  IF p_show_phone_button IS NULL
     OR p_show_whatsapp_button IS NULL
     OR p_ads_enabled IS NULL THEN
    RAISE EXCEPTION 'تنظیمات سراسری معتبر نیست';
  END IF;

  INSERT INTO public.platform_public_feature_settings (
    singleton, show_phone_button, show_whatsapp_button, ads_enabled, updated_at, updated_by
  )
  VALUES (
    true, p_show_phone_button, p_show_whatsapp_button, p_ads_enabled, now(), auth.uid()
  )
  ON CONFLICT (singleton) DO UPDATE SET
    show_phone_button = EXCLUDED.show_phone_button,
    show_whatsapp_button = EXCLUDED.show_whatsapp_button,
    ads_enabled = EXCLUDED.ads_enabled,
    updated_at = now(),
    updated_by = auth.uid();

  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.management_get_public_feature_settings() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.management_set_public_feature_settings(boolean, boolean, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.management_get_public_feature_settings() TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_set_public_feature_settings(boolean, boolean, boolean) TO authenticated;

-- Preserve the existing 17-column public view contract exactly; only its feature source changes.
CREATE OR REPLACE VIEW public.public_store_display_settings AS
SELECT
  s.id,
  s.show_stock,
  s.accepts_cash,
  s.accepts_credit,
  s.accepts_cheque,
  s.accepts_store_pickup,
  COALESCE(s.allow_receipt_upload, true) AS allow_receipt_upload,
  COALESCE(p.show_phone_button, false) AS show_phone_button,
  COALESCE(p.show_whatsapp_button, false) AS show_whatsapp_button,
  COALESCE(p.ads_enabled, false) AS ads_enabled,
  CASE
    WHEN COALESCE(p.show_phone_button, false) OR COALESCE(p.show_whatsapp_button, false)
      THEN s.phone
    ELSE NULL::text
  END AS public_phone,
  COALESCE(shipping.shipping_address_enabled, false) AS shipping_address_enabled,
  COALESCE(shipping.shipping_courier_enabled, false) AS shipping_courier_enabled,
  COALESCE(shipping.shipping_dokanto_fleet_enabled, false) AS shipping_dokanto_fleet_enabled,
  COALESCE(shipping.shipping_post_enabled, false) AS shipping_post_enabled,
  COALESCE(shipping.shipping_tipax_enabled, false) AS shipping_tipax_enabled,
  COALESCE(shipping.shipping_pickup_enabled, false) AS shipping_pickup_enabled
FROM public.stores s
CROSS JOIN public.platform_shipping_settings shipping
CROSS JOIN public.platform_public_feature_settings p
WHERE s.is_active IS TRUE;

GRANT SELECT ON public.public_store_display_settings TO anon, authenticated;
