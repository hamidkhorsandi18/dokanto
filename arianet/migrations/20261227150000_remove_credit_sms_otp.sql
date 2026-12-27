-- DOKANTO: remove SMS-only credit verification database objects.
-- This migration intentionally preserves seller/admin authentication,
-- platform settings, credit accounts, credit ledger, payment parts, cheques,
-- repayment and order history.
--
-- Pre-conditions are checked at execution time. Any unexpected data/schema
-- state raises an exception and aborts instead of deleting data.
-- No CASCADE is used.

BEGIN;

DO $guard$
DECLARE
  v_count bigint;
BEGIN
  IF to_regclass('public.credit_phone_otp_challenges') IS NULL THEN
    RAISE EXCEPTION
      'Expected public.credit_phone_otp_challenges table is missing; reconcile schema';
  END IF;

  EXECUTE 'SELECT count(*) FROM public.credit_phone_otp_challenges'
    INTO v_count;
  IF v_count <> 0 THEN
    RAISE EXCEPTION
      'Refusing SMS cleanup: credit_phone_otp_challenges contains % rows',
      v_count;
  END IF;

  IF to_regclass('public.dokanto_platform_settings') IS NULL THEN
    RAISE EXCEPTION
      'Refusing SMS cleanup: platform settings table is missing';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public'
      AND table_name='dokanto_platform_settings'
      AND column_name='credit_sms_auth_enabled'
  ) THEN
    RAISE EXCEPTION
      'Expected credit_sms_auth_enabled column is missing; reconcile schema';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public'
      AND table_name='dokanto_platform_settings'
      AND column_name='updated_at'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public'
      AND table_name='dokanto_platform_settings'
      AND column_name='updated_by'
  ) THEN
    RAISE EXCEPTION
      'Platform settings schema differs from reviewed structure';
  END IF;

  IF to_regclass('public.store_credit_accounts') IS NULL THEN
    RAISE EXCEPTION
      'Refusing SMS cleanup: store_credit_accounts is missing';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public'
      AND table_name='store_credit_accounts'
      AND column_name='phone_verified_at'
  ) THEN
    RAISE EXCEPTION
      'Expected phone_verified_at column is missing; reconcile schema';
  END IF;

  EXECUTE
    'SELECT count(*) FROM public.store_credit_accounts WHERE phone_verified_at IS NOT NULL'
    INTO v_count;
  IF v_count <> 0 THEN
    RAISE EXCEPTION
      'Refusing SMS cleanup: % credit accounts have phone_verified_at values',
      v_count;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname='public'
      AND tablename='store_credit_accounts'
      AND policyname='store_credit_accounts_owner_select'
  ) THEN
    RAISE EXCEPTION
      'Required seller owner SELECT policy is missing; aborting';
  END IF;

  IF to_regclass('public.store_credit_ledger') IS NULL
     OR to_regclass('public.order_payment_parts') IS NULL
     OR to_regclass('public.order_cheques') IS NULL THEN
    RAISE EXCEPTION
      'A required financial table is missing; aborting SMS cleanup';
  END IF;
END
$guard$;

DROP TABLE public.credit_phone_otp_challenges RESTRICT;

ALTER TABLE public.dokanto_platform_settings
  DROP COLUMN credit_sms_auth_enabled RESTRICT;

ALTER TABLE public.store_credit_accounts
  DROP COLUMN phone_verified_at RESTRICT;

COMMIT;
