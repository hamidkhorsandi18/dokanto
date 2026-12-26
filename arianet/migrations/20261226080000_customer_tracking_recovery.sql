-- DOKANTO tracking recovery: customer name + phone.
-- Remains disabled by default. Name + phone is NOT strong identity verification.
-- Admin must explicitly enable this feature after reviewing the disclosure risk.

CREATE TABLE IF NOT EXISTS public.customer_tracking_recovery_settings (
  id boolean PRIMARY KEY DEFAULT true CHECK (id = true),
  enabled boolean NOT NULL DEFAULT false,
  verification_mode text NOT NULL DEFAULT 'disabled',
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.customer_tracking_recovery_settings
  ADD COLUMN IF NOT EXISTS verification_mode text NOT NULL DEFAULT 'disabled';

ALTER TABLE public.customer_tracking_recovery_settings
  DROP CONSTRAINT IF EXISTS customer_tracking_recovery_settings_verification_mode_check;

ALTER TABLE public.customer_tracking_recovery_settings
  ADD CONSTRAINT customer_tracking_recovery_settings_verification_mode_check
  CHECK (verification_mode IN ('disabled', 'name_phone', 'sms_otp'));

INSERT INTO public.customer_tracking_recovery_settings (id, enabled, verification_mode)
VALUES (true, false, 'disabled')
ON CONFLICT (id) DO NOTHING;

-- Always force the feature off when this migration is first applied.
UPDATE public.customer_tracking_recovery_settings
SET enabled = false, verification_mode = 'disabled', updated_at = now()
WHERE id = true;

ALTER TABLE public.customer_tracking_recovery_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_tracking_recovery_settings FROM PUBLIC, anon, authenticated;

DROP FUNCTION IF EXISTS public.recover_guest_tracking_codes(uuid, text);

CREATE OR REPLACE FUNCTION public.recover_guest_tracking_codes(
  p_store_id uuid,
  p_customer_name text,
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
  v_name text;
BEGIN
  v_phone := pg_catalog.regexp_replace(
    pg_catalog.translate(
      pg_catalog.coalesce(p_customer_phone, ''),
      '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩',
      '01234567890123456789'
    ),
    '[^0-9]', '', 'g'
  );

  v_name := pg_catalog.lower(
    pg_catalog.regexp_replace(
      pg_catalog.btrim(pg_catalog.coalesce(p_customer_name, '')),
      '[[:space:]]+', ' ', 'g'
    )
  );

  IF p_store_id IS NULL
     OR pg_catalog.length(v_name) < 3
     OR pg_catalog.length(v_name) > 120
     OR pg_catalog.length(v_phone) < 10
     OR pg_catalog.length(v_phone) > 15 THEN
    RAISE EXCEPTION 'نام، شماره موبایل یا فروشگاه معتبر نیست';
  END IF;

  SELECT s.enabled, s.verification_mode
    INTO v_enabled, v_mode
  FROM public.customer_tracking_recovery_settings AS s
  WHERE s.id = true;

  IF NOT FOUND OR v_enabled IS NOT TRUE OR v_mode <> 'name_phone' THEN
    RAISE EXCEPTION 'بازیابی کد رهگیری فعلاً توسط مدیریت غیرفعال است';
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
    AND pg_catalog.lower(
      pg_catalog.regexp_replace(
        pg_catalog.btrim(pg_catalog.coalesce(o.customer_name, '')),
        '[[:space:]]+', ' ', 'g'
      )
    ) = v_name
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

REVOKE ALL ON FUNCTION public.recover_guest_tracking_codes(uuid, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.recover_guest_tracking_codes(uuid, text, text) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
