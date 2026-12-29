-- Repair central management RPCs and preserve all public store settings.
CREATE TABLE IF NOT EXISTS public.store_public_features (
  store_id uuid PRIMARY KEY REFERENCES public.stores(id) ON DELETE CASCADE,
  show_phone_button boolean NOT NULL DEFAULT false,
  show_whatsapp_button boolean NOT NULL DEFAULT false,
  ads_enabled boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.store_public_features ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.store_public_features FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.management_list_stores()
RETURNS TABLE (
  id uuid, name text, owner_id uuid, is_active boolean, show_stock boolean,
  accepts_cash boolean, accepts_credit boolean, accepts_cheque boolean,
  accepts_store_pickup boolean, show_phone_button boolean,
  show_whatsapp_button boolean, ads_enabled boolean, created_at timestamptz
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
BEGIN
  IF (auth.jwt()->'app_metadata'->>'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  RETURN QUERY
  SELECT s.id,s.name,s.owner_id,s.is_active,s.show_stock,
    s.accepts_cash,s.accepts_credit,s.accepts_cheque,s.accepts_store_pickup,
    coalesce(f.show_phone_button,false),coalesce(f.show_whatsapp_button,false),
    coalesce(f.ads_enabled,false),s.created_at
  FROM public.stores s
  LEFT JOIN public.store_public_features f ON f.store_id=s.id
  ORDER BY s.created_at DESC;
END;
$function$;

CREATE OR REPLACE FUNCTION public.management_set_store_active(p_store_id uuid,p_is_active boolean)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
BEGIN
  IF (auth.jwt()->'app_metadata'->>'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  IF p_store_id IS NULL OR p_is_active IS NULL THEN RAISE EXCEPTION 'اطلاعات فروشگاه معتبر نیست'; END IF;
  UPDATE public.stores SET is_active=p_is_active WHERE id=p_store_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'فروشگاه پیدا نشد'; END IF;
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.management_set_store_public_features(
  p_store_id uuid,p_show_phone_button boolean,p_show_whatsapp_button boolean,p_ads_enabled boolean
) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
BEGIN
  IF (auth.jwt()->'app_metadata'->>'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  IF p_store_id IS NULL OR p_show_phone_button IS NULL OR p_show_whatsapp_button IS NULL OR p_ads_enabled IS NULL THEN
    RAISE EXCEPTION 'تنظیمات فروشگاه معتبر نیست';
  END IF;
  INSERT INTO public.store_public_features(store_id,show_phone_button,show_whatsapp_button,ads_enabled,updated_at)
  VALUES(p_store_id,p_show_phone_button,p_show_whatsapp_button,p_ads_enabled,now())
  ON CONFLICT(store_id) DO UPDATE SET
    show_phone_button=EXCLUDED.show_phone_button,
    show_whatsapp_button=EXCLUDED.show_whatsapp_button,
    ads_enabled=EXCLUDED.ads_enabled,updated_at=now();
  RETURN true;
END;
$function$;

-- Re-apply authenticated execution grants for the global shipping controls.
GRANT EXECUTE ON FUNCTION public.management_get_shipping_methods() TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_set_shipping_methods(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_list_stores() TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_set_store_active(uuid,boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_set_store_public_features(uuid,boolean,boolean,boolean) TO authenticated;

-- Keep the existing shipping and receipt columns while restoring store-level public feature flags.
CREATE OR REPLACE VIEW public.public_store_display_settings AS
SELECT
  s.id,s.show_stock,s.accepts_cash,s.accepts_credit,s.accepts_cheque,s.accepts_store_pickup,
  coalesce(s.allow_receipt_upload,true) AS allow_receipt_upload,
  coalesce(f.show_phone_button,false) AS show_phone_button,
  coalesce(f.show_whatsapp_button,false) AS show_whatsapp_button,
  coalesce(f.ads_enabled,false) AS ads_enabled,
  CASE WHEN coalesce(f.show_phone_button,false) OR coalesce(f.show_whatsapp_button,false)
    THEN s.phone ELSE NULL END AS public_phone,
  coalesce(g.shipping_address_enabled,false) AS shipping_address_enabled,
  coalesce(g.shipping_courier_enabled,false) AS shipping_courier_enabled,
  coalesce(g.shipping_dokanto_fleet_enabled,false) AS shipping_dokanto_fleet_enabled,
  coalesce(g.shipping_post_enabled,false) AS shipping_post_enabled,
  coalesce(g.shipping_tipax_enabled,false) AS shipping_tipax_enabled,
  coalesce(g.shipping_pickup_enabled,false) AS shipping_pickup_enabled
FROM public.stores s
CROSS JOIN public.platform_shipping_settings g
LEFT JOIN public.store_public_features f ON f.store_id=s.id
WHERE s.is_active IS TRUE;
GRANT SELECT ON public.public_store_display_settings TO anon,authenticated;
