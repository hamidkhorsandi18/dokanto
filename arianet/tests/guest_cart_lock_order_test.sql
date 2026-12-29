-- Contract checks for the owner-bound reservation and checkout lock-order migration.
-- Run after 20261226150000_disable_unbound_cart_reservations.sql and
-- 20261227210000_harden_guest_cart_reservation_lock_order.sql have been applied.

BEGIN;

DO $test$
DECLARE
  v_reserve text;
  v_checkout text;
BEGIN
  IF to_regprocedure('public.reserve_guest_cart_item(uuid,uuid,uuid,integer)') IS NULL
     OR to_regprocedure('public.create_guest_order_v5(uuid,uuid,text,text,text,jsonb,text,uuid)') IS NULL THEN
    RAISE EXCEPTION 'Secure guest reservation or checkout RPC is missing';
  END IF;

  IF NOT has_function_privilege('authenticated','public.reserve_guest_cart_item(uuid,uuid,uuid,integer)','EXECUTE')
     OR has_function_privilege('anon','public.reserve_guest_cart_item(uuid,uuid,uuid,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'Guest reservation RPC grants are incorrect';
  END IF;

  IF NOT has_function_privilege('authenticated','public.create_guest_order_v5(uuid,uuid,text,text,text,jsonb,text,uuid)','EXECUTE')
     OR has_function_privilege('anon','public.create_guest_order_v5(uuid,uuid,text,text,text,jsonb,text,uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'Guest checkout RPC grants are incorrect';
  END IF;

  IF has_function_privilege('anon','public.reserve_cart_item(uuid,uuid,uuid,integer)','EXECUTE')
     OR has_function_privilege('authenticated','public.reserve_cart_item(uuid,uuid,uuid,integer)','EXECUTE')
     OR has_function_privilege('anon','public.create_guest_order_v4(uuid,uuid,text,text,text,jsonb,text,uuid)','EXECUTE')
     OR has_function_privilege('authenticated','public.create_guest_order_v4(uuid,uuid,text,text,text,jsonb,text,uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'Unbound legacy cart RPCs must remain disabled';
  END IF;

  v_reserve := pg_get_functiondef('public.reserve_guest_cart_item(uuid,uuid,uuid,integer)'::regprocedure);
  v_checkout := pg_get_functiondef('public.create_guest_order_v5(uuid,uuid,text,text,text,jsonb,text,uuid)'::regprocedure);

  IF position('gc.user_id = v_user_id' IN v_reserve) = 0
     OR position('gc.user_id = v_user_id' IN v_reserve) > position('pg_advisory_xact_lock' IN v_reserve)
     OR position('pg_advisory_xact_lock' IN v_reserve) = 0
     OR position('guest_carts' IN v_reserve) = 0
     OR position('cart_reservations' IN v_reserve) = 0
     OR position('products' IN v_reserve) = 0 THEN
    RAISE EXCEPTION 'Reservation function is missing required lock stages';
  END IF;

  IF position('gc.user_id = auth.uid()' IN v_checkout) = 0
     OR position('gc.user_id = auth.uid()' IN v_checkout) > position('pg_advisory_xact_lock' IN v_checkout)
     OR position('pg_advisory_xact_lock' IN v_checkout) = 0
     OR position('ORDER BY ids.product_id' IN v_checkout) = 0
     OR position('FOR UPDATE' IN v_checkout) = 0
     OR position('cart_reservations' IN v_checkout) = 0 THEN
    RAISE EXCEPTION 'Checkout function is missing deterministic lock ordering';
  END IF;
END;
$test$;

ROLLBACK;
