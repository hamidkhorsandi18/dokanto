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
