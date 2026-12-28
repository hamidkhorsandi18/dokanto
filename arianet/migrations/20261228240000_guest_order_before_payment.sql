-- DOKANTO: create the order first; payment is submitted afterwards.
-- Keeps the secure guest-cart reservation and idempotency checks in create_guest_order_v5.
CREATE OR REPLACE FUNCTION public.create_guest_order_before_payment_v1(
  p_cart_id uuid,
  p_store_id uuid,
  p_customer_name text,
  p_customer_phone text,
  p_shipping_address text,
  p_items jsonb,
  p_discount_code text,
  p_order_request_id uuid,
  p_fulfillment_method text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_tracking_token uuid;
BEGIN
  IF p_fulfillment_method IS NULL
     OR p_fulfillment_method NOT IN ('delivery', 'store_pickup') THEN
    RAISE EXCEPTION 'روش تحویل سفارش معتبر نیست';
  END IF;

  IF p_fulfillment_method = 'store_pickup'
     AND NOT EXISTS (
       SELECT 1
       FROM public.stores AS s
       WHERE s.id = p_store_id
         AND s.is_active IS TRUE
         AND s.accepts_store_pickup IS TRUE
     ) THEN
    RAISE EXCEPTION 'تحویل حضوری توسط این فروشگاه فعال نیست';
  END IF;

  v_tracking_token := public.create_guest_order_v5(
    p_cart_id,
    p_store_id,
    p_customer_name,
    p_customer_phone,
    p_shipping_address,
    p_items,
    p_discount_code,
    p_order_request_id
  );

  UPDATE public.orders AS o
  SET fulfillment_method = p_fulfillment_method,
      updated_at = now()
  WHERE o.tracking_token = v_tracking_token
    AND o.store_id = p_store_id
    AND o.customer_phone = trim(p_customer_phone);

  IF NOT FOUND THEN
    RAISE EXCEPTION 'سفارش برای ثبت روش تحویل پیدا نشد';
  END IF;

  RETURN v_tracking_token;
END;
$function$;

REVOKE ALL ON FUNCTION public.create_guest_order_before_payment_v1(
  uuid, uuid, text, text, text, jsonb, text, uuid, text
) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.create_guest_order_before_payment_v1(
  uuid, uuid, text, text, text, jsonb, text, uuid, text
) TO anon, authenticated;

COMMENT ON FUNCTION public.create_guest_order_before_payment_v1(
  uuid, uuid, text, text, text, jsonb, text, uuid, text
) IS 'Creates a guest order using secure cart reservations and idempotency; payment is intentionally submitted separately after order creation.';
