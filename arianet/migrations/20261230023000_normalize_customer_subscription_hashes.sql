-- Normalize subscription-code digests consistently.
-- UUID text is generated in lowercase; the customer receives uppercase hex.
-- Hashing the normalized lowercase value makes both paths identical.
UPDATE public.customer_subscriptions
SET subscription_code_hash = md5(lower(subscription_code_hash))
WHERE subscription_code_hash <> lower(subscription_code_hash);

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
  VALUES(p_store_id,v_name,v_phone,v_address,v_postal,md5(lower(replace(v_code::text,'-',''))),true,auth.uid(),now())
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
  v_hex:=lower(regexp_replace(coalesce(p_code,''),'[^0-9A-Fa-f]','','g'));
  IF length(v_hex)<>32 THEN RAISE EXCEPTION 'کد اشتراک نامعتبر یا غیرفعال است'; END IF;
  SELECT jsonb_build_object('store_id',c.store_id,'customer_name',c.customer_name,
    'customer_phone',c.customer_phone,'shipping_address',c.shipping_address,'postal_code',c.postal_code)
  INTO v_profile FROM public.customer_subscriptions c
  WHERE c.store_id=p_store_id AND c.subscription_code_hash=md5(v_hex) AND c.is_active IS TRUE;
  IF v_profile IS NULL THEN RAISE EXCEPTION 'کد اشتراک نامعتبر یا غیرفعال است'; END IF;
  RETURN v_profile;
END;
$function$;

CREATE OR REPLACE FUNCTION public.create_guest_order_before_payment_v3(
  p_cart_id uuid,p_store_id uuid,p_customer_name text,p_customer_phone text,p_shipping_address text,
  p_items jsonb,p_discount_code text,p_order_request_id uuid,p_fulfillment_method text,p_shipping_method text,
  p_recipient_name text,p_recipient_address text,p_recipient_phone text,p_recipient_postal_code text,
  p_customer_subscription_code text
)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
DECLARE
  v_name text:=p_customer_name;
  v_phone text:=p_customer_phone;
  v_address text:=p_shipping_address;
  v_recipient_name text:=p_recipient_name;
  v_recipient_address text:=p_recipient_address;
  v_recipient_phone text:=p_recipient_phone;
  v_recipient_postal text:=p_recipient_postal_code;
  v_code text;
  v_profile record;
BEGIN
  IF nullif(trim(coalesce(p_customer_subscription_code,'')),'') IS NOT NULL THEN
    IF NOT COALESCE((SELECT p.customer_subscription_enabled
      FROM public.platform_public_feature_settings p WHERE p.singleton IS TRUE),false) THEN
      RAISE EXCEPTION 'قابلیت کد اشتراک در حال حاضر فعال نیست';
    END IF;
    v_code:=lower(regexp_replace(p_customer_subscription_code,'[^0-9A-Fa-f]','','g'));
    IF length(v_code)<>32 THEN RAISE EXCEPTION 'کد اشتراک نامعتبر یا غیرفعال است'; END IF;
    SELECT c.customer_name,c.customer_phone,c.shipping_address,c.postal_code
    INTO v_profile
    FROM public.customer_subscriptions c
    JOIN public.stores s ON s.id=c.store_id AND s.is_active IS TRUE
    WHERE c.store_id=p_store_id AND c.subscription_code_hash=md5(v_code) AND c.is_active IS TRUE;
    IF NOT FOUND THEN RAISE EXCEPTION 'کد اشتراک نامعتبر یا غیرفعال است'; END IF;
    v_name:=v_profile.customer_name;
    v_phone:=v_profile.customer_phone;
    v_address:=v_profile.shipping_address;
    IF p_shipping_method IN ('post','tipax') THEN
      v_recipient_name:=v_profile.customer_name;
      v_recipient_address:=v_profile.shipping_address;
      v_recipient_phone:=v_profile.customer_phone;
      v_recipient_postal:=v_profile.postal_code;
    END IF;
  END IF;
  RETURN public.create_guest_order_before_payment_v2(
    p_cart_id,p_store_id,v_name,v_phone,v_address,p_items,p_discount_code,
    p_order_request_id,p_fulfillment_method,p_shipping_method,
    v_recipient_name,v_recipient_address,v_recipient_phone,v_recipient_postal
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.create_guest_order_before_payment_v3(uuid,uuid,text,text,text,jsonb,text,uuid,text,text,text,text,text,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_guest_order_before_payment_v3(uuid,uuid,text,text,text,jsonb,text,uuid,text,text,text,text,text,text,text) TO anon,authenticated;
