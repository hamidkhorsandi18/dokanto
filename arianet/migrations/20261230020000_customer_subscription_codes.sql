-- DOKANTO customer subscription codes: per-store reusable customer profiles.
ALTER TABLE public.platform_public_feature_settings
  ADD COLUMN IF NOT EXISTS customer_subscription_enabled boolean NOT NULL DEFAULT false;

CREATE TABLE IF NOT EXISTS public.customer_subscriptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  customer_name text NOT NULL,
  customer_phone text NOT NULL,
  shipping_address text NOT NULL,
  postal_code text NOT NULL,
  subscription_code uuid NOT NULL DEFAULT gen_random_uuid(),
  is_active boolean NOT NULL DEFAULT true,
  created_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT customer_subscriptions_name_check CHECK (length(trim(customer_name)) >= 2),
  CONSTRAINT customer_subscriptions_phone_check CHECK (length(customer_phone) BETWEEN 10 AND 15),
  CONSTRAINT customer_subscriptions_address_check CHECK (length(trim(shipping_address)) >= 5),
  CONSTRAINT customer_subscriptions_postal_check CHECK (postal_code ~ '^[0-9]{10}$'),
  CONSTRAINT customer_subscriptions_code_unique UNIQUE (subscription_code),
  CONSTRAINT customer_subscriptions_store_phone_unique UNIQUE (store_id, customer_phone)
);

CREATE INDEX IF NOT EXISTS customer_subscriptions_store_active_idx
  ON public.customer_subscriptions(store_id, is_active);

ALTER TABLE public.customer_subscriptions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_subscriptions FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.management_get_public_feature_settings()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
DECLARE v_settings jsonb;
BEGIN
  IF (auth.jwt()->'app_metadata'->>'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  SELECT jsonb_build_object(
    'show_phone_button',p.show_phone_button,
    'show_whatsapp_button',p.show_whatsapp_button,
    'ads_enabled',p.ads_enabled,
    'customer_subscription_enabled',p.customer_subscription_enabled
  ) INTO v_settings
  FROM public.platform_public_feature_settings p WHERE p.singleton IS TRUE;
  RETURN COALESCE(v_settings,jsonb_build_object(
    'show_phone_button',false,'show_whatsapp_button',false,
    'ads_enabled',false,'customer_subscription_enabled',false
  ));
END;
$function$;

CREATE OR REPLACE FUNCTION public.management_set_public_feature_settings_v2(
  p_show_phone_button boolean,p_show_whatsapp_button boolean,
  p_ads_enabled boolean,p_customer_subscription_enabled boolean
)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
BEGIN
  IF (auth.jwt()->'app_metadata'->>'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
    RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
  END IF;
  IF p_show_phone_button IS NULL OR p_show_whatsapp_button IS NULL
     OR p_ads_enabled IS NULL OR p_customer_subscription_enabled IS NULL THEN
    RAISE EXCEPTION 'تنظیمات سراسری معتبر نیست';
  END IF;
  INSERT INTO public.platform_public_feature_settings (
    singleton,show_phone_button,show_whatsapp_button,ads_enabled,
    customer_subscription_enabled,updated_at,updated_by
  ) VALUES (
    true,p_show_phone_button,p_show_whatsapp_button,p_ads_enabled,
    p_customer_subscription_enabled,now(),auth.uid()
  )
  ON CONFLICT(singleton) DO UPDATE SET
    show_phone_button=EXCLUDED.show_phone_button,
    show_whatsapp_button=EXCLUDED.show_whatsapp_button,
    ads_enabled=EXCLUDED.ads_enabled,
    customer_subscription_enabled=EXCLUDED.customer_subscription_enabled,
    updated_at=now(),updated_by=auth.uid();
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_public_customer_subscription_enabled()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog','public'
AS $function$
  SELECT COALESCE((SELECT p.customer_subscription_enabled
    FROM public.platform_public_feature_settings p WHERE p.singleton IS TRUE),false);
$function$;

CREATE OR REPLACE FUNCTION public.seller_list_customer_subscriptions_v1(p_store_id uuid)
RETURNS TABLE(id uuid,customer_name text,customer_phone text,shipping_address text,postal_code text,is_active boolean,created_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'ورود فروشنده الزامی است'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.stores s WHERE s.id=p_store_id AND s.owner_id=auth.uid()) THEN
    RAISE EXCEPTION 'این فروشگاه متعلق به شما نیست';
  END IF;
  RETURN QUERY SELECT c.id,c.customer_name,c.customer_phone,c.shipping_address,c.postal_code,c.is_active,c.created_at
    FROM public.customer_subscriptions c WHERE c.store_id=p_store_id ORDER BY c.created_at DESC;
END;
$function$;

CREATE OR REPLACE FUNCTION public.seller_create_customer_subscription_v1(
  p_store_id uuid,p_customer_name text,p_customer_phone text,p_shipping_address text,p_postal_code text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
DECLARE
  v_name text:=trim(coalesce(p_customer_name,''));
  v_phone text;
  v_address text:=trim(coalesce(p_shipping_address,''));
  v_postal text;
  v_code uuid:=gen_random_uuid();
  v_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'ورود فروشنده الزامی است'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.stores s WHERE s.id=p_store_id AND s.owner_id=auth.uid()) THEN
    RAISE EXCEPTION 'این فروشگاه متعلق به شما نیست';
  END IF;
  v_phone:=regexp_replace(translate(trim(coalesce(p_customer_phone,'')),
    '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩','01234567890123456789'),'[^0-9]','','g');
  v_postal:=regexp_replace(translate(trim(coalesce(p_postal_code,'')),
    '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩','01234567890123456789'),'[^0-9]','','g');
  IF length(v_name)<2 OR length(v_name)>120 OR length(v_phone)<10 OR length(v_phone)>15
     OR length(v_address)<5 OR length(v_address)>1000 OR v_postal !~ '^[0-9]{10}$' THEN
    RAISE EXCEPTION 'اطلاعات مشتری معتبر نیست؛ کد پستی باید ۱۰ رقم باشد';
  END IF;
  INSERT INTO public.customer_subscriptions(store_id,customer_name,customer_phone,shipping_address,postal_code,subscription_code,is_active,created_by,updated_at)
  VALUES(p_store_id,v_name,v_phone,v_address,v_postal,v_code,true,auth.uid(),now())
  ON CONFLICT(store_id,customer_phone) DO UPDATE SET
    customer_name=EXCLUDED.customer_name,shipping_address=EXCLUDED.shipping_address,
    postal_code=EXCLUDED.postal_code,subscription_code=EXCLUDED.subscription_code,
    is_active=true,updated_at=now()
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('id',v_id,'code',upper(replace(v_code::text,'-','')),
    'customer_name',v_name,'customer_phone',v_phone);
END;
$function$;

CREATE OR REPLACE FUNCTION public.seller_set_customer_subscription_active_v1(p_subscription_id uuid,p_is_active boolean)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'ورود فروشنده الزامی است'; END IF;
  IF p_subscription_id IS NULL OR p_is_active IS NULL THEN RAISE EXCEPTION 'اطلاعات کد اشتراک معتبر نیست'; END IF;
  UPDATE public.customer_subscriptions c SET is_active=p_is_active,updated_at=now()
  FROM public.stores s WHERE c.id=p_subscription_id AND s.id=c.store_id AND s.owner_id=auth.uid();
  IF NOT FOUND THEN RAISE EXCEPTION 'کد اشتراک پیدا نشد یا دسترسی ندارید'; END IF;
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_customer_subscription_v1(p_store_id uuid,p_code text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public'
AS $function$
DECLARE v_hex text; v_code uuid; v_profile jsonb;
BEGIN
  IF NOT COALESCE((SELECT p.customer_subscription_enabled
    FROM public.platform_public_feature_settings p WHERE p.singleton IS TRUE),false) THEN
    RAISE EXCEPTION 'قابلیت کد اشتراک در حال حاضر فعال نیست';
  END IF;
  IF p_store_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.stores s WHERE s.id=p_store_id AND s.is_active IS TRUE) THEN
    RAISE EXCEPTION 'فروشگاه در دسترس نیست';
  END IF;
  v_hex:=upper(regexp_replace(coalesce(p_code,''),'[^0-9A-Fa-f]','','g'));
  IF length(v_hex)<>32 THEN RAISE EXCEPTION 'کد اشتراک نامعتبر یا غیرفعال است'; END IF;
  v_code:=(substr(v_hex,1,8)||'-'||substr(v_hex,9,4)||'-'||substr(v_hex,13,4)||'-'||
    substr(v_hex,17,4)||'-'||substr(v_hex,21,12))::uuid;
  SELECT jsonb_build_object('store_id',c.store_id,'customer_name',c.customer_name,
    'customer_phone',c.customer_phone,'shipping_address',c.shipping_address,'postal_code',c.postal_code)
  INTO v_profile FROM public.customer_subscriptions c
  WHERE c.store_id=p_store_id AND c.subscription_code=v_code AND c.is_active IS TRUE;
  IF v_profile IS NULL THEN RAISE EXCEPTION 'کد اشتراک نامعتبر یا غیرفعال است'; END IF;
  RETURN v_profile;
END;
$function$;

REVOKE ALL ON FUNCTION public.management_set_public_feature_settings_v2(boolean,boolean,boolean,boolean) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.get_public_customer_subscription_enabled() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.seller_list_customer_subscriptions_v1(uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.seller_create_customer_subscription_v1(uuid,text,text,text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.seller_set_customer_subscription_active_v1(uuid,boolean) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.get_customer_subscription_v1(uuid,text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.management_set_public_feature_settings_v2(boolean,boolean,boolean,boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_public_customer_subscription_enabled() TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.seller_list_customer_subscriptions_v1(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.seller_create_customer_subscription_v1(uuid,text,text,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.seller_set_customer_subscription_active_v1(uuid,boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_customer_subscription_v1(uuid,text) TO anon,authenticated;
