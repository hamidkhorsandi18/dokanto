# DOKANTO — Live Schema and Migration Audit for Per-Store SMS OTP

Date: 2026-12-27
Status: read-only audit and recommendations. No database, migration, function, SMS provider, or website was changed.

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

## Live SMS and credit schema

Read-only table inspection confirmed:
- `dokanto_platform_settings` exists with `credit_sms_auth_enabled boolean NOT NULL DEFAULT false`, RLS enabled, no policies, and the row-level platform switch was previously verified false.
- `credit_phone_otp_challenges` exists with account_id, phone, purpose, otp_hash, expires_at, attempts, max_attempts, verified_at, consumed_at, and created_at. RLS is enabled and no policies exist.
- `store_credit_accounts.phone_verified_at timestamptz NULL` exists. The account table also has per-store phone uniqueness, credit_limit, and is_active.
- `stores` currently has accepts_credit but no per-store SMS OTP enablement field.

## Security design consequence

Do not add a per-store SMS enablement boolean directly to `stores` without a broader authorization redesign. The current `stores_owner_access` policy grants the store owner ALL operations on their store row. A new column could therefore become seller-editable, violating the product rule that only Dokanto management controls SMS OTP.

Preferred direction: a separate per-store feature/settings table with RLS enabled and no direct client write policies, accessed only through a server-side function that verifies a trusted Dokanto management identity. Keep the existing global platform switch as a master gate. A store setting being enabled must never override a disabled global switch or an unavailable SMS provider.

## Unresolved prerequisite: management identity

Before implementing the management-only function, inspect and document how Dokanto management accounts are securely identified (for example, a trusted server-verified role/claim or a dedicated management-membership table). Do not trust a role or store ID supplied by the browser. The current audit did not establish an existing management-role authorization mechanism.

## SMS provider status

The connected Arianet SMS integration still exposes read-only API operations only. The SMS application was last observed as pending_review with direct_send=false. Do not invent a send endpoint, send test messages, or incur SMS charges until an approved send API is documented and available.

## Safe next steps

1. Reconcile repository migration files against the four live applied records and live schema. Preserve existing data and the whole-Toman finance schema.
2. Inspect current auth roles/claims and define a trusted management identity.
3. Only then prepare a new additive migration for a separate per-store feature setting and audit fields.
4. Add management-only read/update functions; leave sellers without write access.
5. Implement OTP request/verify functions and integrate SMS only after provider approval and a documented send API.
6. Keep all work on `hamidkhorsandi18-patch-1`. No production branch or site changes.

## Explicit non-actions

- No SQL executed and no migration applied.
- No function created, edited, or deployed.
- No SMS sent and no charges incurred.
- No site deployment and no change to `main`.
