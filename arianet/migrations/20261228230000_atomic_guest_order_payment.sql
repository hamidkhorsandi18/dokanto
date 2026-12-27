-- DOKANTO: atomic guest checkout + payment parts.
-- Requires 20261227190000_secure_guest_payment_workflow_v2.sql first.
-- This migration creates only the checkout wrapper; it does not deploy or run
-- any payment workflow by itself. The wrapper keeps order creation and payment
-- component creation in one PostgreSQL transaction: any payment validation
-- failure rolls back create_guest_order_v5 and its stock/cart mutations.

CREATE OR REPLACE FUNCTION public.create_guest_order_with_payment_parts_v1(
  p_cart_id uuid,
  p_store_id uuid,
  p_customer_name text,
  p_customer_phone text,
  p_shipping_address text,
  p_items jsonb,
  p_discount_code text,
  p_order_request_id uuid,
  p_fulfillment_method text,
  p_payment_request_id uuid,
  p_parts jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_tracking_token uuid;
  v_order_id uuid;
  v_final_amount numeric;
  v_payment jsonb;
BEGIN
  IF p_order_request_id IS NULL OR p_payment_request_id IS NULL THEN
    RAISE EXCEPTION 'شناسه درخواست سفارش و پرداخت الزامی است';
  END IF;

  IF p_fulfillment_method IS NULL
     OR p_fulfillment_method NOT IN ('delivery', 'store_pickup') THEN
    RAISE EXCEPTION 'روش تحویل سفارش معتبر نیست';
  END IF;

  IF p_parts IS NULL
     OR jsonb_typeof(p_parts) IS DISTINCT FROM 'array'
     OR jsonb_array_length(p_parts) < 1 THEN
    RAISE EXCEPTION 'حداقل یک جزء پرداخت الزامی است';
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

  -- The existing v5 function validates guest-cart ownership, product prices,
  -- stock reservations, discounts, and the order request's idempotency.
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

  -- v5 predates fulfillment selection; persist the validated choice while
  -- still inside this transaction and before payment creation.
  UPDATE public.orders AS o
  SET fulfillment_method = p_fulfillment_method,
      updated_at = now()
  WHERE o.tracking_token = v_tracking_token
    AND o.store_id = p_store_id
    AND o.customer_phone = trim(p_customer_phone)
  RETURNING o.id, o.final_amount
  INTO v_order_id, v_final_amount;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'سفارش ایجادشده برای تکمیل پرداخت پیدا نشد';
  END IF;

  -- v2 validates exact whole-Toman totals, methods, cheque fields, phone,
  -- credit availability/reservations, and payment-request idempotency.
  -- Because this call shares the transaction, any exception rolls back the
  -- order created above as well as its order items and reservation changes.
  v_payment := public.create_guest_payment_parts_v2(
    v_tracking_token,
    p_customer_phone,
    p_payment_request_id,
    p_parts
  );

  IF v_payment IS NULL
     OR jsonb_typeof(v_payment) IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_payment->'parts') IS DISTINCT FROM 'array'
     OR jsonb_array_length(v_payment->'parts') < 1
     OR v_payment->>'tracking_token' IS DISTINCT FROM v_tracking_token::text THEN
    RAISE EXCEPTION 'پاسخ معتبر از ثبت اجزای پرداخت دریافت نشد';
  END IF;

  RETURN jsonb_build_object(
    'order_id', v_order_id,
    'tracking_token', v_tracking_token,
    'final_amount', v_final_amount,
    'payment', v_payment
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.create_guest_order_with_payment_parts_v1(
  uuid, uuid, text, text, text, jsonb, text, uuid, text, uuid, jsonb
) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.create_guest_order_with_payment_parts_v1(
  uuid, uuid, text, text, text, jsonb, text, uuid, text, uuid, jsonb
) TO anon, authenticated;

COMMENT ON FUNCTION public.create_guest_order_with_payment_parts_v1(
  uuid, uuid, text, text, text, jsonb, text, uuid, text, uuid, jsonb
) IS 'Atomic guest checkout: creates an order and its payment parts in one transaction; payment failure rolls back the order.';
