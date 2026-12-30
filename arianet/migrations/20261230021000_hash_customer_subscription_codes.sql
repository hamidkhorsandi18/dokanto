-- Store only a one-way digest of customer subscription codes.
-- The code contains 122 bits of UUIDv4 entropy; MD5 is used as a fast lookup digest,
-- not as a password hash. A leaked table cannot directly reveal usable codes.
ALTER TABLE public.customer_subscriptions
  ADD COLUMN IF NOT EXISTS subscription_code_hash text;

UPDATE public.customer_subscriptions
SET subscription_code_hash = md5(replace(subscription_code::text,'-',''))
WHERE subscription_code_hash IS NULL;

ALTER TABLE public.customer_subscriptions
  ALTER COLUMN subscription_code_hash SET NOT NULL;

ALTER TABLE public.customer_subscriptions
  DROP CONSTRAINT IF EXISTS customer_subscriptions_code_unique;

CREATE UNIQUE INDEX IF NOT EXISTS customer_subscriptions_code_hash_unique
  ON public.customer_subscriptions(subscription_code_hash);

ALTER TABLE public.customer_subscriptions
  DROP COLUMN IF EXISTS subscription_code;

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
  INSERT INTO public.customer_subscriptions(store_id,customer_name,customer_phone,shipping_address,postal_code,subscription_code_hash,is_active,created_by,updated_at)
  VALUES(p_store_id,v_name,v_phone,v_address,v_postal,md5(replace(v_code::text,'-','')),true,auth.uid(),now())
  ON CONFLICT(store_id,customer_phone) DO UPDATE SET
    customer_name=EXCLUDED.customer_name,shipping_address=EXCLUDED.shipping_address,
    postal_code=EXCLUDED.postal_code,subscription_code_hash=EXCLUDED.subscription_code_hash,
    is_active=true,updated_at=now()
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('id',v_id,'code',upper(replace(v_code::text,'-','')),
    'customer_name',v_name,'customer_phone',v_phone);
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_customer_subscription_v1(p_store_id uuid,p_code text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public'
AS $function$
DECLARE v_hex text; v_profile jsonb;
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
  SELECT jsonb_build_object('store_id',c.store_id,'customer_name',c.customer_name,
    'customer_phone',c.customer_phone,'shipping_address',c.shipping_address,'postal_code',c.postal_code)
  INTO v_profile FROM public.customer_subscriptions c
  WHERE c.store_id=p_store_id AND c.subscription_code_hash=md5(v_hex) AND c.is_active IS TRUE;
  IF v_profile IS NULL THEN RAISE EXCEPTION 'کد اشتراک نامعتبر یا غیرفعال است'; END IF;
  RETURN v_profile;
END;
$function$;
