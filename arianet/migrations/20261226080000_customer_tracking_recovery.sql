-- Customer tracking-code recovery (initially disabled; admin setting controls exposure).
CREATE TABLE IF NOT EXISTS public.customer_tracking_recovery_settings (
  id boolean PRIMARY KEY DEFAULT true CHECK (id = true),
  enabled boolean NOT NULL DEFAULT false,
  verification_mode text NOT NULL DEFAULT 'disabled'
    CHECK (verification_mode IN ('disabled', 'none', 'sms_otp')),
  updated_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO public.customer_tracking_recovery_settings (id, enabled, verification_mode)
VALUES (true, false, 'disabled')
ON CONFLICT (id) DO NOTHING;

ALTER TABLE public.customer_tracking_recovery_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_tracking_recovery_settings FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.recover_guest_tracking_codes(
  p_store_id uuid,
  p_customer_phone text
)
RETURNS TABLE (
  tracking_token uuid,
  created_at timestamptz,
  order_status text,
  payment_status text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_enabled boolean;
  v_mode text;
  v_phone text;
BEGIN
  v_phone := pg_catalog.regexp_replace(
    pg_catalog.translate(
      pg_catalog.coalesce(p_customer_phone, ''),
      '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩',
      '01234567890123456789'
    ),
    '[^0-9]', '', 'g'
  );

  IF p_store_id IS NULL OR pg_catalog.length(v_phone) < 10
     OR pg_catalog.length(v_phone) > 15 THEN
    RAISE EXCEPTION 'شماره موبایل یا فروشگاه معتبر نیست';
  END IF;

  SELECT s.enabled, s.verification_mode
    INTO v_enabled, v_mode
  FROM public.customer_tracking_recovery_settings AS s
  WHERE s.id = true;

  IF NOT FOUND OR v_enabled IS NOT TRUE OR v_mode = 'disabled' THEN
    RAISE EXCEPTION 'بازیابی کد رهگیری فعلاً توسط مدیریت غیرفعال است';
  END IF;

  IF v_mode <> 'none' THEN
    RAISE EXCEPTION 'روش تأیید پیامکی هنوز راه‌اندازی نشده است';
  END IF;

  PERFORM 1
  FROM public.stores AS st
  WHERE st.id = p_store_id AND st.is_active = true;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'فروشگاه فعال نیست';
  END IF;

  RETURN QUERY
  SELECT o.tracking_token, o.created_at, o.order_status, o.payment_status
  FROM public.orders AS o
  WHERE o.store_id = p_store_id
    AND pg_catalog.regexp_replace(
      pg_catalog.translate(
        o.customer_phone,
        '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩',
        '01234567890123456789'
      ),
      '[^0-9]', '', 'g'
    ) = v_phone
  ORDER BY o.created_at DESC
  LIMIT 20;
END;
$function$;

REVOKE ALL ON FUNCTION public.recover_guest_tracking_codes(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.recover_guest_tracking_codes(uuid, text) TO anon, authenticated;
