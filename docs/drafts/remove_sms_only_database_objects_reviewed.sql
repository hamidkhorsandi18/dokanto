-- DOKANTO: reviewed SMS/OTP-only database cleanup draft.
-- Target: Arianet project 221837893110 / iran-1
-- Branch: hamidkhorsandi18-patch-1
--
-- IMPORTANT:
--   * DRAFT ONLY. This file is intentionally outside arianet/migrations/.
--   * Do NOT execute until the applied-migration checksum/history mismatch
--     has been reconciled and this exact SQL has received separate approval.
--   * No CASCADE is used. Unexpected dependencies must stop the operation.
--
-- Verified live schema on 2026-12-27:
--   * credit_phone_otp_challenges exists, RLS enabled, no policies/triggers,
--     no inbound FK dependants; its only FK points to store_credit_accounts.
--   * dokanto_platform_settings has id, credit_sms_auth_enabled, updated_at,
--     updated_by; retain the table, PK, id check, updated_by FK, and RLS.
--   * store_credit_accounts.phone_verified_at is nullable and has no known
--     view/function/trigger dependency. Retain the account table, ledger FK,
--     owner SELECT policy, all other columns, constraints and indexes.
--   * The OTP table was previously observed to contain zero rows, and
--     phone_verified_at had zero non-NULL rows. Re-check at execution time.
--
-- Never remove: store_credit_accounts, store_credit_ledger, credit limits,
-- account status, repayments, order/payment history, or ordinary auth.
-- Never modify Arianet account-level/shared SMS settings.

BEGIN;

DO $guard$
DECLARE
  v_count bigint;
BEGIN
  -- OTP table: preserve data; refuse to drop if any challenge rows exist.
  IF to_regclass('public.credit_phone_otp_challenges') IS NOT NULL THEN
    EXECUTE 'SELECT count(*) FROM public.credit_phone_otp_challenges'
      INTO v_count;
    IF v_count <> 0 THEN
      RAISE EXCEPTION
        'Refusing cleanup: credit_phone_otp_challenges contains % rows',
        v_count;
    END IF;
  END IF;

  -- Settings table must remain; only its SMS-specific column is eligible.
  IF to_regclass('public.dokanto_platform_settings') IS NULL THEN
    RAISE EXCEPTION
      'Expected public.dokanto_platform_settings to exist; inspect schema before proceeding';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'dokanto_platform_settings'
      AND column_name = 'credit_sms_auth_enabled'
  ) THEN
    RAISE EXCEPTION
      'Expected credit_sms_auth_enabled column is absent; reconcile schema before proceeding';
  END IF;

  -- Credit-account table and non-SMS fields must remain intact.
  IF to_regclass('public.store_credit_accounts') IS NULL THEN
    RAISE EXCEPTION
      'Refusing cleanup: public.store_credit_accounts is missing';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'store_credit_accounts'
      AND column_name = 'phone_verified_at'
  ) THEN
    RAISE EXCEPTION
      'Expected phone_verified_at column is absent; reconcile schema before proceeding';
  END IF;

  EXECUTE
    'SELECT count(*) FROM public.store_credit_accounts WHERE phone_verified_at IS NOT NULL'
    INTO v_count;
  IF v_count <> 0 THEN
    RAISE EXCEPTION
      'Refusing cleanup: % credit accounts have phone_verified_at values',
      v_count;
  END IF;

  -- Require the retained settings columns and account policy prerequisites.
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='dokanto_platform_settings'
      AND column_name='updated_at'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='dokanto_platform_settings'
      AND column_name='updated_by'
  ) THEN
    RAISE EXCEPTION
      'Settings table shape differs from reviewed schema; stop and reconcile';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname='public' AND tablename='store_credit_accounts'
      AND policyname='store_credit_accounts_owner_select'
  ) THEN
    RAISE EXCEPTION
      'Required seller owner SELECT policy is missing; stop and investigate';
  END IF;
END
$guard$;

-- RESTRICT is PostgreSQL's default: any unexpected inbound dependency aborts.
DROP TABLE IF EXISTS public.credit_phone_otp_challenges RESTRICT;

-- Keep the settings table and all non-SMS columns/constraints.
ALTER TABLE public.dokanto_platform_settings
  DROP COLUMN credit_sms_auth_enabled RESTRICT;

-- Remove only the unused OTP verification timestamp; keep credit accounts.
ALTER TABLE public.store_credit_accounts
  DROP COLUMN phone_verified_at RESTRICT;

COMMIT;
