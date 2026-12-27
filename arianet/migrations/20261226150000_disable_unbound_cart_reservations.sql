-- DOKANTO security hardening:
-- Disable legacy cart RPCs that accept caller-chosen cart UUIDs without proving
-- ownership. The owner-bound get_or_create_guest_cart, reserve_guest_cart_item
-- and create_guest_order_v5 RPCs remain the supported authenticated guest flow.
-- The storefront must never fall back to the legacy reserve_cart_item or v4 RPC.
REVOKE ALL ON FUNCTION public.reserve_cart_item(uuid, uuid, uuid, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.reserve_cart_item(uuid, uuid, uuid, integer) FROM anon;
REVOKE ALL ON FUNCTION public.reserve_cart_item(uuid, uuid, uuid, integer) FROM authenticated;

-- Keep the reservation worker callable only by the database owner/service role.
REVOKE ALL ON FUNCTION public.release_expired_cart_reservations() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.release_expired_cart_reservations() FROM anon;
REVOKE ALL ON FUNCTION public.release_expired_cart_reservations() FROM authenticated;

-- The v4 checkout is an unbound legacy path. Keep it disabled; the storefront
-- uses the owner-bound v5 flow instead.
REVOKE ALL ON FUNCTION public.create_guest_order_v4(uuid, uuid, text, text, text, jsonb, text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.create_guest_order_v4(uuid, uuid, text, text, text, jsonb, text, uuid) FROM anon;
REVOKE ALL ON FUNCTION public.create_guest_order_v4(uuid, uuid, text, text, text, jsonb, text, uuid) FROM authenticated;
