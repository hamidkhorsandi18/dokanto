# DOKANTO — Live Schema and Migration Audit

Date: 2026-12-27
Status: historical read-only audit. SMS/OTP feature is now cancelled by product decision; this audit is retained to guide safe technical cleanup.

## Live Arianet migration history

Project: 221837893110
Region: iran-1
Branch inspected: hamidkhorsandi18-patch-1

Arianet currently records exactly these four applied migrations:
- 20260101000000_example.sql
- 20261227090000_guest_cart_ownership.sql
- 20261227110000_store_stock_display_setting.sql
- 20261227120000_guest_cart_read_reservations.sql

The repository's `arianet/migrations` directory also contains files not present in Arianet's applied history:
- 20261226230000_guest_order_status_v2.sql
- 20261227100000_guest_cart_reservation_5_minutes.sql
- 20261227130000_payment_parts_cheques_credit_ledger.sql
- 20261227140000_payment_parts_cheques_credit_ledger.sql

The two finance migrations conflict in definitions. The live finance schema was previously inspected as matching the 13:00 whole-Toman version, but neither finance migration appears in Arianet's applied history. Do not run the pending migrations as a batch or deploy the Git branch until every mismatch is reconciled. In particular, do not replay the 14:00 finance migration.

## Live SMS-only schema objects

A fresh read-only schema inspection on 2026-12-27 confirmed:
- `public.dokanto_platform_settings` exists with `credit_sms_auth_enabled boolean NOT NULL DEFAULT false`; RLS is enabled and there are no policies.
- `public.credit_phone_otp_challenges` exists with account_id, phone, purpose, otp_hash, expiry, attempt counters, verified_at, consumed_at, and created_at. RLS is enabled, no policies exist, and the table has no inbound foreign-key dependants.
- `public.store_credit_accounts.phone_verified_at timestamptz NULL` exists.
- The two currently inspected customer/seller frontend files contain no SMS/OTP workflow references.
- The customer credit ledger, credit limits, account active/suspended state, and seller approval flow are separate from SMS/OTP and must remain.

## Final product decision

Dokanto SMS sending and credit-purchase OTP are cancelled. Do not implement:
- SMS OTP or phone verification through SMS.
- SMS order or credit notifications.
- Global or per-store SMS switches, management screens, SMS reporting, or SMS provider integration.

Ordinary seller/customer account authentication remains. Credit purchase eligibility is based on the seller-managed credit account and the seller's approval, not SMS verification.

## Safe technical cleanup requirements

1. Reconcile repository migration files against Arianet's four live applied records and live schema. Preserve the existing whole-Toman finance schema.
2. Inspect database functions and all dependencies before dropping SMS-only tables or columns.
3. Confirm whether any OTP challenge rows exist without exposing phone numbers or OTP hashes. Preserve or securely dispose of such data according to the user's retention decision.
4. Prepare a new migration that removes only SMS-specific objects: the OTP challenge table, the platform SMS switch/table if it has no other purpose, and the credit-account phone_verified_at column if no other feature uses it.
5. Do not drop credit accounts, credit limits, ledger entries, orders, order history, or ordinary auth settings.
6. Do not apply the migration or deploy until the migration-history mismatch is reconciled and the reviewed migration passes a dry run.

## Provider account boundary

The connected Arianet SMS integration was previously observed to expose read-only operations only; the application was pending review and direct_send=false. Do not send messages, buy service, configure credentials, or alter unrelated Arianet account-level SMS settings for this Dokanto removal.

## Explicit non-actions

- No SQL executed and no migration applied.
- No function created, edited, or deployed.
- No SMS sent and no charges incurred.
- No site deployment and no change to `main`.
- This commit changes documentation only; database cleanup remains pending.
