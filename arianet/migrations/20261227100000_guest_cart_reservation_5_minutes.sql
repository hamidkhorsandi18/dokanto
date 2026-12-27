-- Change secure guest-cart reservations from 15 minutes to 5 minutes.
CREATE OR REPLACE FUNCTION public.reserve_guest_cart_item(
  p_cart_id uuid,
  p_store_id uuid,
  p_product_id uuid,
  p_quantity integer
)
RETURNS timestamptz
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_user_id uuid;
  v_stock integer;
  v_old_quantity integer := 0;
  v_delta integer;
  v_expires timestamptz;
BEGIN
  v_user_id := auth.uid();

  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'برای رزرو کالا نشست مهمان معتبر لازم است';
  END IF;

  IF p_cart_id IS NULL OR p_store_id IS NULL OR p_product_id IS NULL
     OR p_quantity IS NULL OR p_quantity < 0 THEN
    RAISE EXCEPTION 'اطلاعات رزرو معتبر نیست';
  END IF;

  PERFORM 1
  FROM public.guest_carts gc
  WHERE gc.id = p_cart_id
    AND gc.user_id = v_user_id
    AND gc.store_id = p_store_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'این سبد خرید متعلق به نشست شما نیست';
  END IF;

  PERFORM public.release_expired_cart_reservations();

  PERFORM 1 FROM public.stores s
  WHERE s.id = p_store_id AND s.is_active = true;
  IF NOT FOUND THEN RAISE EXCEPTION 'فروشگاه فعال نیست'; END IF;

  SELECT p.stock INTO v_stock
  FROM public.products p
  WHERE p.id = p_product_id AND p.store_id = p_store_id
    AND p.is_active = true
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'کالا پیدا نشد یا غیرفعال است'; END IF;

  SELECT r.quantity INTO v_old_quantity
  FROM public.cart_reservations r
  WHERE r.cart_id = p_cart_id AND r.product_id = p_product_id
  FOR UPDATE;
  v_old_quantity := coalesce(v_old_quantity, 0);
  v_delta := p_quantity - v_old_quantity;

  IF v_delta > v_stock THEN
    RAISE EXCEPTION 'موجودی کالا کافی نیست';
  END IF;

  IF v_delta <> 0 THEN
    UPDATE public.products
    SET stock = stock - v_delta
    WHERE id = p_product_id;
  END IF;

  IF p_quantity = 0 THEN
    DELETE FROM public.cart_reservations
    WHERE cart_id = p_cart_id AND product_id = p_product_id;
    RETURN now();
  END IF;

  v_expires := now() + interval '5 minutes';
  INSERT INTO public.cart_reservations(cart_id, store_id, product_id, quantity, expires_at, updated_at)
  VALUES (p_cart_id, p_store_id, p_product_id, p_quantity, v_expires, now())
  ON CONFLICT (cart_id, product_id)
  DO UPDATE SET store_id = EXCLUDED.store_id,
                quantity = EXCLUDED.quantity,
                expires_at = EXCLUDED.expires_at,
                updated_at = now();
  RETURN v_expires;
END;
$function$;
