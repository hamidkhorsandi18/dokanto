-- Global shipping methods are controlled only by platform administrators.
CREATE TABLE IF NOT EXISTS public.platform_shipping_settings (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton IS TRUE),
  shipping_address_enabled boolean NOT NULL DEFAULT true,
  shipping_courier_enabled boolean NOT NULL DEFAULT true,
  shipping_dokanto_fleet_enabled boolean NOT NULL DEFAULT true,
  shipping_post_enabled boolean NOT NULL DEFAULT true,
  shipping_tipax_enabled boolean NOT NULL DEFAULT true,
  shipping_pickup_enabled boolean NOT NULL DEFAULT true,
  updated_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO public.platform_shipping_settings(singleton) VALUES(true)
ON CONFLICT(singleton) DO NOTHING;
ALTER TABLE public.platform_shipping_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.platform_shipping_settings FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.management_get_shipping_methods()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
DECLARE v jsonb;
BEGIN
 IF (auth.jwt()->'app_metadata'->>'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
   RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
 END IF;
 SELECT jsonb_build_object(
  'address',shipping_address_enabled,'courier',shipping_courier_enabled,
  'dokanto_fleet',shipping_dokanto_fleet_enabled,'post',shipping_post_enabled,
  'tipax',shipping_tipax_enabled,'pickup',shipping_pickup_enabled)
 INTO v FROM public.platform_shipping_settings WHERE singleton IS TRUE;
 RETURN coalesce(v,'{}'::jsonb);
END;
$function$;

CREATE OR REPLACE FUNCTION public.management_set_shipping_methods(p_methods jsonb)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
BEGIN
 IF (auth.jwt()->'app_metadata'->>'dokanto_role') IS DISTINCT FROM 'platform_admin' THEN
   RAISE EXCEPTION 'اجازه دسترسی مدیریت دکانتو را ندارید';
 END IF;
 IF jsonb_typeof(p_methods) IS DISTINCT FROM 'object'
  OR jsonb_typeof(p_methods->'address') IS DISTINCT FROM 'boolean'
  OR jsonb_typeof(p_methods->'courier') IS DISTINCT FROM 'boolean'
  OR jsonb_typeof(p_methods->'dokanto_fleet') IS DISTINCT FROM 'boolean'
  OR jsonb_typeof(p_methods->'post') IS DISTINCT FROM 'boolean'
  OR jsonb_typeof(p_methods->'tipax') IS DISTINCT FROM 'boolean'
  OR jsonb_typeof(p_methods->'pickup') IS DISTINCT FROM 'boolean' THEN
   RAISE EXCEPTION 'وضعیت همه روش‌های ارسال باید مشخص شود';
 END IF;
 UPDATE public.platform_shipping_settings SET
  shipping_address_enabled=(p_methods->>'address')::boolean,
  shipping_courier_enabled=(p_methods->>'courier')::boolean,
  shipping_dokanto_fleet_enabled=(p_methods->>'dokanto_fleet')::boolean,
  shipping_post_enabled=(p_methods->>'post')::boolean,
  shipping_tipax_enabled=(p_methods->>'tipax')::boolean,
  shipping_pickup_enabled=(p_methods->>'pickup')::boolean,updated_at=now()
 WHERE singleton IS TRUE;
 RETURN true;
END;
$function$;
REVOKE ALL ON FUNCTION public.management_get_shipping_methods() FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.management_set_shipping_methods(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.management_get_shipping_methods() TO authenticated;
GRANT EXECUTE ON FUNCTION public.management_set_shipping_methods(jsonb) TO authenticated;

CREATE OR REPLACE VIEW public.public_store_display_settings AS
SELECT s.id,s.show_stock,s.accepts_cash,s.accepts_credit,s.accepts_cheque,s.accepts_store_pickup,
 coalesce(f.show_phone_button,false) AS show_phone_button,
 coalesce(f.show_whatsapp_button,false) AS show_whatsapp_button,
 coalesce(f.ads_enabled,false) AS ads_enabled,
 CASE WHEN coalesce(f.show_phone_button,false) OR coalesce(f.show_whatsapp_button,false) THEN s.phone ELSE NULL END AS public_phone,
 coalesce(s.allow_receipt_upload,true) AS allow_receipt_upload,
 coalesce(g.shipping_address_enabled,false) AS shipping_address_enabled,
 coalesce(g.shipping_courier_enabled,false) AS shipping_courier_enabled,
 coalesce(g.shipping_dokanto_fleet_enabled,false) AS shipping_dokanto_fleet_enabled,
 coalesce(g.shipping_post_enabled,false) AS shipping_post_enabled,
 coalesce(g.shipping_tipax_enabled,false) AS shipping_tipax_enabled,
 coalesce(g.shipping_pickup_enabled,false) AS shipping_pickup_enabled
FROM public.stores s
LEFT JOIN public.store_public_features f ON f.store_id=s.id
CROSS JOIN public.platform_shipping_settings g
WHERE s.is_active IS TRUE;
GRANT SELECT ON public.public_store_display_settings TO anon,authenticated;

-- Add explicit shipping choices and postal/Tipax recipient details.
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS shipping_method text NOT NULL DEFAULT 'address',
  ADD COLUMN IF NOT EXISTS recipient_name text,
  ADD COLUMN IF NOT EXISTS recipient_address text,
  ADD COLUMN IF NOT EXISTS recipient_phone text,
  ADD COLUMN IF NOT EXISTS recipient_postal_code text;

ALTER TABLE public.orders DROP CONSTRAINT IF EXISTS orders_shipping_method_check;
ALTER TABLE public.orders ADD CONSTRAINT orders_shipping_method_check
  CHECK (shipping_method IN ('address','courier','dokanto_fleet','post','tipax','pickup'));

CREATE OR REPLACE FUNCTION public.create_guest_order_before_payment_v2(
  p_cart_id uuid,p_store_id uuid,p_customer_name text,p_customer_phone text,
  p_shipping_address text,p_items jsonb,p_discount_code text,p_order_request_id uuid,
  p_fulfillment_method text,p_shipping_method text,
  p_recipient_name text DEFAULT NULL,p_recipient_address text DEFAULT NULL,
  p_recipient_phone text DEFAULT NULL,p_recipient_postal_code text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog','public'
AS $function$
DECLARE
  v_method text := coalesce(nullif(trim(p_shipping_method),''),'address');
  v_fulfillment text := coalesce(nullif(trim(p_fulfillment_method),''),'delivery');
  v_address text;
  v_tracking_token uuid;
  v_enabled boolean;
BEGIN
  IF v_fulfillment NOT IN ('delivery','store_pickup') THEN RAISE EXCEPTION 'روش دریافت سفارش معتبر نیست'; END IF;
  IF v_method NOT IN ('address','courier','dokanto_fleet','post','tipax','pickup') THEN RAISE EXCEPTION 'روش ارسال معتبر نیست'; END IF;
  IF v_fulfillment='store_pickup' THEN
    IF v_method<>'pickup' THEN RAISE EXCEPTION 'روش ارسال برای تحویل حضوری معتبر نیست'; END IF;
    IF NOT EXISTS(SELECT 1 FROM public.stores s WHERE s.id=p_store_id AND s.is_active IS TRUE AND s.accepts_store_pickup IS TRUE) THEN RAISE EXCEPTION 'تحویل حضوری توسط این فروشگاه فعال نیست'; END IF;
    v_address := 'تحویل حضوری از فروشگاه';
  ELSE
    IF v_method='pickup' THEN RAISE EXCEPTION 'روش تحویل حضوری انتخاب نشده است'; END IF;
    IF v_method IN ('post','tipax') THEN
      IF nullif(trim(p_recipient_name),'') IS NULL OR nullif(trim(p_recipient_address),'') IS NULL OR nullif(trim(p_recipient_phone),'') IS NULL OR coalesce(trim(p_recipient_postal_code),'') !~ '^[0-9۰-۹]{10}$' THEN
        RAISE EXCEPTION 'اطلاعات گیرنده پست یا تیپاکس کامل و معتبر نیست';
      END IF;
      v_address := trim(p_recipient_address);
    ELSE
      IF nullif(trim(p_shipping_address),'') IS NULL THEN RAISE EXCEPTION 'آدرس تحویل سفارش الزامی است'; END IF;
      v_address := trim(p_shipping_address);
    END IF;
  END IF;
  SELECT CASE v_method
    WHEN 'address' THEN shipping_address_enabled
    WHEN 'courier' THEN shipping_courier_enabled
    WHEN 'dokanto_fleet' THEN shipping_dokanto_fleet_enabled
    WHEN 'post' THEN shipping_post_enabled
    WHEN 'tipax' THEN shipping_tipax_enabled
    WHEN 'pickup' THEN shipping_pickup_enabled
  END INTO v_enabled FROM public.platform_shipping_settings WHERE singleton IS TRUE;
  IF v_enabled IS DISTINCT FROM TRUE THEN RAISE EXCEPTION 'این روش ارسال در حال حاضر توسط مدیریت دکانتو غیرفعال است'; END IF;

  v_tracking_token := public.create_guest_order_v5(p_cart_id,p_store_id,p_customer_name,p_customer_phone,v_address,p_items,p_discount_code,p_order_request_id);
  UPDATE public.orders o SET fulfillment_method=v_fulfillment,shipping_address=v_address,shipping_method=v_method,
    recipient_name=CASE WHEN v_method IN ('post','tipax') THEN trim(p_recipient_name) ELSE NULL END,
    recipient_address=CASE WHEN v_method IN ('post','tipax') THEN trim(p_recipient_address) ELSE NULL END,
    recipient_phone=CASE WHEN v_method IN ('post','tipax') THEN trim(p_recipient_phone) ELSE NULL END,
    recipient_postal_code=CASE WHEN v_method IN ('post','tipax') THEN trim(p_recipient_postal_code) ELSE NULL END,
    updated_at=now()
  WHERE o.tracking_token=v_tracking_token AND o.store_id=p_store_id AND o.customer_phone=trim(p_customer_phone);
  IF NOT FOUND THEN RAISE EXCEPTION 'سفارش برای ثبت روش ارسال پیدا نشد'; END IF;
  RETURN v_tracking_token;
END;
$function$;

REVOKE ALL ON FUNCTION public.create_guest_order_before_payment_v2(uuid,uuid,text,text,text,jsonb,text,uuid,text,text,text,text,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_guest_order_before_payment_v2(uuid,uuid,text,text,text,jsonb,text,uuid,text,text,text,text,text,text) TO anon,authenticated;
