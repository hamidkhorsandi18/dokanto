-- Expose only public checkout capability flags for active stores.
-- Keep the existing view columns first; append the new flags for compatibility.
-- Preserve the live public_store_display_settings view definition and all existing columns.
-- This migration only needs to retain its existing SELECT grant; checkout reads
-- the fulfillment capability directly from stores inside the SECURITY DEFINER RPC.
GRANT SELECT ON public.public_store_display_settings TO anon, authenticated;

-- Add fulfillment selection without changing the already-live v5 order function.
-- A distinct internal idempotency key per fulfillment mode prevents a retry
-- from silently changing a previously-created delivery order into pickup.
CREATE OR REPLACE FUNCTION public.create_guest_order_v6(
  p_cart_id uuid,
  p_store_id uuid,
  p_customer_name text,
  p_customer_phone text,
  p_shipping_address text,
  p_items jsonb,
  p_discount_code text,
  p_request_id uuid,
  p_fulfillment_method text DEFAULT 'delivery'
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_active boolean;
  v_accepts_pickup boolean;
  v_method text;
  v_address text;
  v_internal_request_id uuid;
  v_tracking_token uuid;
BEGIN
  v_method := coalesce(nullif(trim(p_fulfillment_method), ''), 'delivery');

  IF v_method NOT IN ('delivery', 'store_pickup') THEN
    RAISE EXCEPTION 'روش دریافت سفارش معتبر نیست';
  END IF;

  IF p_request_id IS NULL THEN
    RAISE EXCEPTION 'شناسه درخواست الزامی است';
  END IF;

  SELECT s.is_active, s.accepts_store_pickup
  INTO v_active, v_accepts_pickup
  FROM public.stores AS s
  WHERE s.id = p_store_id;

  IF NOT FOUND OR v_active IS NOT TRUE THEN
    RAISE EXCEPTION 'فروشگاه فعال نیست';
  END IF;

  IF v_method = 'store_pickup' AND v_accepts_pickup IS NOT TRUE THEN
    RAISE EXCEPTION 'تحویل حضوری توسط این فروشگاه فعال نیست';
  END IF;

  v_address := CASE
    WHEN v_method = 'store_pickup' THEN 'تحویل حضوری از فروشگاه'
    ELSE p_shipping_address
  END;

  IF v_method = 'delivery' THEN
    -- Preserve compatibility with the existing v5 function during a staged rollout.
    v_internal_request_id := p_request_id;
  ELSE
    v_internal_request_id := (
      substr(pg_catalog.md5(p_request_id::text || ':' || v_method), 1, 8) || '-' ||
      substr(pg_catalog.md5(p_request_id::text || ':' || v_method), 9, 4) || '-' ||
      substr(pg_catalog.md5(p_request_id::text || ':' || v_method), 13, 4) || '-' ||
      substr(pg_catalog.md5(p_request_id::text || ':' || v_method), 17, 4) || '-' ||
      substr(pg_catalog.md5(p_request_id::text || ':' || v_method), 21, 12)
    )::uuid;
  END IF;

  v_tracking_token := public.create_guest_order_v5(
    p_cart_id,
    p_store_id,
    p_customer_name,
    p_customer_phone,
    v_address,
    p_items,
    p_discount_code,
    v_internal_request_id
  );

  UPDATE public.orders AS o
  SET fulfillment_method = v_method,
      shipping_address = v_address,
      updated_at = pg_catalog.now()
  WHERE o.tracking_token = v_tracking_token
    AND o.store_id = p_store_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ثبت روش دریافت سفارش ناموفق بود';
  END IF;

  RETURN v_tracking_token;
END;
$function$;

REVOKE ALL ON FUNCTION public.create_guest_order_v6(
  uuid, uuid, text, text, text, jsonb, text, uuid, text
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_guest_order_v6(
  uuid, uuid, text, text, text, jsonb, text, uuid, text
) TO authenticated;
