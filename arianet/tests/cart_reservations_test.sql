-- آزمون یکپارچگی رزرو سبد خرید دکانتو
-- فقط روی فروشگاه آزمایشی اجرا شود.
-- تمام تغییرات داخل تراکنش هستند و در انتها ROLLBACK می‌شوند.
-- این فایل را در SQL Editor اجرا کنید؛ روی دیتابیس اصلی اجرا نکنید.

BEGIN;

DO $preflight$
BEGIN
  -- reserve_cart_item و release_expired_cart_reservations سراسری هستند.
  -- برای جلوگیری از دست‌کاری/قفل موقت رزروهای دیگر، فقط وقتی اجرا شود
  -- که هیچ رزرو منقضی‌نشده‌ای در کل پایگاه‌داده وجود نداشته باشد.
  IF EXISTS (
    SELECT 1
    FROM public.cart_reservations
    WHERE expires_at <= now()
  ) THEN
    RAISE EXCEPTION 'آزمون متوقف شد: در پایگاه‌داده رزرو منقضی وجود دارد. ابتدا وضعیت رزروها را بررسی کنید و در زمان خلوت دوباره اقدام کنید.';
  END IF;
END
$preflight$;

DO $test$
DECLARE
  v_store_id uuid := '6d28c532-3cb8-4593-867a-f7629b9e3eb0';
  v_product_id uuid := 'b52c0420-8261-49ab-8eec-91cc36990383';
  v_cart_id uuid := gen_random_uuid();
  v_other_cart_id uuid := gen_random_uuid();
  v_before integer;
  v_after integer;
  v_released integer;
  v_expires timestamptz;
  v_reserved_quantity integer;
  v_blocked boolean := false;
BEGIN
  SELECT stock INTO v_before
  FROM public.products
  WHERE id = v_product_id
    AND store_id = v_store_id
    AND is_active = true
  FOR UPDATE;

  IF NOT FOUND OR v_before IS NULL THEN
    RAISE EXCEPTION 'کالای آزمایشی فعال یا موجودی معتبر پیدا نشد؛ آزمون متوقف شد.';
  END IF;
  IF v_before < 3 THEN
    RAISE EXCEPTION 'برای اجرای آزمون، موجودی اولیه باید حداقل ۳ باشد؛ موجودی فعلی: %', v_before;
  END IF;

  -- رزرو اولیه باید موجودی را دقیقاً به همان تعداد کم کند.
  v_expires := public.reserve_cart_item(v_cart_id, v_store_id, v_product_id, 2);
  SELECT quantity INTO v_reserved_quantity
  FROM public.cart_reservations
  WHERE cart_id = v_cart_id AND store_id = v_store_id AND product_id = v_product_id;
  IF v_reserved_quantity <> 2 OR v_expires <= now() THEN
    RAISE EXCEPTION 'ثبت ردیف رزرو یا زمان انقضای ۱۵ دقیقه‌ای ناموفق بود.';
  END IF;
  SELECT stock INTO v_after FROM public.products WHERE id = v_product_id;
  IF v_after <> v_before - 2 THEN
    RAISE EXCEPTION 'آزمون رزرو اولیه ناموفق: موجودی %، انتظار %', v_after, v_before - 2;
  END IF;

  -- تمدید رزرو با همان تعداد نباید موجودی را دوباره کم کند.
  PERFORM public.reserve_cart_item(v_cart_id, v_store_id, v_product_id, 2);
  SELECT stock INTO v_after FROM public.products WHERE id = v_product_id;
  IF v_after <> v_before - 2 THEN
    RAISE EXCEPTION 'تمدید رزرو باعث کسر دوباره موجودی شد.';
  END IF;

  -- افزایش تعداد باید فقط اختلاف را کم کند، نه کل تعداد را.
  PERFORM public.reserve_cart_item(v_cart_id, v_store_id, v_product_id, 3);
  SELECT stock INTO v_after FROM public.products WHERE id = v_product_id;
  IF v_after <> v_before - 3 THEN
    RAISE EXCEPTION 'آزمون افزایش تعداد ناموفق: موجودی %، انتظار %', v_after, v_before - 3;
  END IF;

  -- کاهش تعداد باید اختلاف را به موجودی برگرداند.
  PERFORM public.reserve_cart_item(v_cart_id, v_store_id, v_product_id, 1);
  SELECT stock INTO v_after FROM public.products WHERE id = v_product_id;
  IF v_after <> v_before - 1 THEN
    RAISE EXCEPTION 'آزمون کاهش تعداد ناموفق: موجودی %، انتظار %', v_after, v_before - 1;
  END IF;

  -- حذف کالا از سبد باید تمام رزرو همان کالا را آزاد کند.
  PERFORM public.reserve_cart_item(v_cart_id, v_store_id, v_product_id, 0);
  SELECT stock INTO v_after FROM public.products WHERE id = v_product_id;
  IF v_after <> v_before THEN
    RAISE EXCEPTION 'آزمون آزادسازی دستی ناموفق: موجودی %، انتظار %', v_after, v_before;
  END IF;

  -- انقضای رزرو باید موجودی را برگرداند.
  PERFORM public.reserve_cart_item(v_cart_id, v_store_id, v_product_id, 2);
  UPDATE public.cart_reservations
  SET expires_at = now() - interval '1 minute'
  WHERE cart_id = v_cart_id AND product_id = v_product_id;
  v_released := public.release_expired_cart_reservations();
  SELECT stock INTO v_after FROM public.products WHERE id = v_product_id;
  IF v_released < 1 OR v_after <> v_before THEN
    RAISE EXCEPTION 'آزمون انقضای رزرو ناموفق: تعداد آزادشده %، موجودی %، انتظار %', v_released, v_after, v_before;
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.cart_reservations
    WHERE cart_id = v_cart_id AND product_id = v_product_id
  ) THEN
    RAISE EXCEPTION 'ردیف رزرو منقضی‌شده حذف نشده است.';
  END IF;

  -- سبد دوم نباید بتواند بیش از موجودی باقی‌مانده رزرو کند.
  PERFORM public.reserve_cart_item(v_cart_id, v_store_id, v_product_id, v_before);
  BEGIN
    PERFORM public.reserve_cart_item(v_other_cart_id, v_store_id, v_product_id, 1);
  EXCEPTION WHEN check_violation OR no_data_found OR raise_exception THEN
    v_blocked := true;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'آزمون جلوگیری از رزرو بیش از موجودی ناموفق بود.';
  END IF;

  -- پاک‌سازی داخل همین تراکنش؛ ROLLBACK پایین همه چیز را برمی‌گرداند.
  PERFORM public.reserve_cart_item(v_cart_id, v_store_id, v_product_id, 0);
  SELECT stock INTO v_after FROM public.products WHERE id = v_product_id;
  IF v_after <> v_before THEN
    RAISE EXCEPTION 'آزمون بازگردانی نهایی موجودی ناموفق: % در برابر %', v_after, v_before;
  END IF;

  RAISE NOTICE 'همه آزمون‌های رزرو سبد با موفقیت گذشتند.';
END
$test$;

ROLLBACK;
