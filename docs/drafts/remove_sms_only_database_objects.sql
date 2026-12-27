-- DOKANTO: draft only; DO NOT EXECUTE until migration history is reconciled.
-- Purpose: remove SMS/OTP-only database objects after the product decision.
-- Project: 221837893110 / iran-1
-- Branch: hamidkhorsandi18-patch-1
--
-- Read-only dependency checks on 2026-12-27:
--   * credit_phone_otp_challenges has zero rows and no inbound FK dependants.
--   * Its only outbound FK points to store_credit_accounts(id); dropping the
--     OTP table does not affect the referenced credit account table.
--   * store_credit_accounts.phone_verified_at has zero non-NULL rows.
--   * dokanto_platform_settings is SMS-only; it has no inbound FK dependants.
--   * No public database function definition references these SMS objects.
--   * No public triggers were found; no public views reference these objects.
--   * The two deployed Edge Functions are unrelated to SMS/OTP.
--
-- Safety:
--   * No CASCADE is used. PostgreSQL must stop if an unexpected dependency exists.
--   * Do not drop store_credit_accounts, store_credit_ledger, credit limits,
--     repayments, orders, order history, or ordinary auth settings.
--   * Do not modify Arianet account-level SMS product settings.
--   * Do not run this draft as SQL Editor text until the migration mismatch is
--     reconciled and this exact change has been reviewed.
--
-- Proposed migration statements (not executed):
DROP TABLE public.credit_phone_otp_challenges;
DROP TABLE public.dokanto_platform_settings;
ALTER TABLE public.store_credit_accounts
  DROP COLUMN phone_verified_at;
