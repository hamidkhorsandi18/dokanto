-- Enforce customer subscription identity at the trusted order-creation boundary.
-- The browser's prefill is only a convenience; it is never authoritative.
CREATE OR REPLACE FUNCTION public.create_guest_order_before_payment_v3(
  p_cart_id uuid,
  p_store_id uuid,
  p_customer_name text,
  p_customer_phone text,
  p_shipping_address text,
  p_items jsonb,
  p_discount_code text,
  p_order_request_id uuid,
  p_fulfillment_method text,
  p_shipping_method text,
  p_recipient_name text,
  p_recipient_address text,
  p_recipient_phone text,
  p_recipient_postal_code text,
  p_customer_subscription_code text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog','public','auth'
AS $function$
DECLARE
  v_name text := p_customer_name;
  v_phone text := p_customer_phone;
  v_address text := p_shipping_address;
  v_recipient_name text := p_recipient_name;
  v_recipient_address text := p_recipient_address;
  v_recipient_phone text := p_recipient_phone;
  v_recipient_postal text := p_recipient_postal_code;
  v_code text;
  v_profile record;
BEGIN
  IF nullif(trim(coalesce(p_customer_subscription_code,'')),'') IS NOT NULL THEN
    IF NOT COALESCE((
      SELECT p.customer_subscription_enabled
      FROM public.platform_public_feature_settings p
      WHERE p.singleton IS TRUE
    ),false) THEN
      RAISE EXCEPTION 'قابلیت کد اشتراک در حال حاضر فعال نیست';
    END IF;

    v_code := upper(regexp_replace(p_customer_subscription_code,'[^0-9A-Fa-f]','','g'));
    IF length(v_code) <> 32 THEN
      RAISE EXCEPTION 'کد اشتراک نامعتبر یا غیرفعال است';
    END IF;

    SELECT c.customer_name,c.customer_phone,c.shipping_address,c.postal_code
    INTO v_profile
    FROM public.customer_subscriptions c
    JOIN public.stores s ON s.id=c.store_id AND s.is_active IS TRUE
    WHERE c.store_id=p_store_id
      AND c.subscription_code_hash=md5(v_code)
      AND c.is_active IS TRUE;

    IF NOT FOUND THEN RAISE EXCEPTION 'کد اشتراک نامعتبر یا غیرفعال است'; END IF;

    v_name := v_profile.customer_name;
    v_phone := v_profile.customer_phone;
    v_address := v_profile.shipping_address;
    IF p_shipping_method IN ('post','tipax') THEN
      v_recipient_name := v_profile.customer_name;
      v_recipient_address := v_profile.shipping_address;
      v_recipient_phone := v_profile.customer_phone;
      v_recipient_postal := v_profile.postal_code;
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
