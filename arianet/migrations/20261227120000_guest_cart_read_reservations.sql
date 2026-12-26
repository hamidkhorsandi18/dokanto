-- Read only the authenticated guest cart's still-active reservations.
CREATE OR REPLACE FUNCTION public.get_guest_cart_reservations(
  p_cart_id uuid,
  p_store_id uuid
)
RETURNS TABLE(product_id uuid, quantity integer, expires_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'نشست مهمان معتبر نیست';
  END IF;

  IF p_cart_id IS NULL OR p_store_id IS NULL OR NOT EXISTS (
    SELECT 1
    FROM public.guest_carts gc
    WHERE gc.id = p_cart_id
      AND gc.user_id = auth.uid()
      AND gc.store_id = p_store_id
  ) THEN
    RAISE EXCEPTION 'این سبد خرید متعلق به نشست شما نیست';
  END IF;

  PERFORM public.release_expired_cart_reservations();

  RETURN QUERY
  SELECT cr.product_id, cr.quantity, cr.expires_at
  FROM public.cart_reservations cr
  WHERE cr.cart_id = p_cart_id
    AND cr.store_id = p_store_id
    AND cr.expires_at > now()
  ORDER BY cr.created_at;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_guest_cart_reservations(uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_guest_cart_reservations(uuid, uuid) TO authenticated;
