-- DOKANTO security hardening:
-- The current public storefront does not yet establish a server-issued cart
-- session or prove ownership of p_cart_id. Until that flow is implemented,
-- anonymous callers must not be allowed to reserve arbitrary stock by choosing
-- arbitrary UUIDs. Existing checkout v2 remains unchanged.
REVOKE ALL ON FUNCTION public.reserve_cart_item(uuid, uuid, uuid, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.reserve_cart_item(uuid, uuid, uuid, integer) FROM anon;
REVOKE ALL ON FUNCTION public.reserve_cart_item(uuid, uuid, uuid, integer) FROM authenticated;

-- Keep the reservation worker callable only by the database owner/service role.
REVOKE ALL ON FUNCTION public.release_expired_cart_reservations() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.release_expired_cart_reservations() FROM anon;
REVOKE ALL ON FUNCTION public.release_expired_cart_reservations() FROM authenticated;

-- The v4 checkout is not wired into the live storefront yet. Do not expose
-- this function to anonymous callers until a token-bound cart-session flow
-- and matching client integration are deployed together.
REVOKE ALL ON FUNCTION public.create_guest_order_v4(uuid, uuid, text, text, text, jsonb, text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.create_guest_order_v4(uuid, uuid, text, text, text, jsonb, text, uuid) FROM anon;
REVOKE ALL ON FUNCTION public.create_guest_order_v4(uuid, uuid, text, text, text, jsonb, text, uuid) FROM authenticated;
