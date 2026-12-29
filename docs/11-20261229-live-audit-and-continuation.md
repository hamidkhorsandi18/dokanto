# Dokanto live audit and continuation record

Date: 2026-12-29
Project: Arianet Dokanto (221837893110, iran-1)
Branch: `hamidkhorsandi18-patch-1`

## Deployment state

- Independent test site: `dokanto-patch1-test`, deployment 1179, ready/live.
- Test URL: https://dokanto-patch1-test.site.arianet.app
- Latest Git preview: deployment 2217, ready; preview URL https://hamidkhorsandi18-patch-1--dokanto.site.arianet.app
- Production site `dokanto`: live deployment 556 remains unchanged. No production publish was performed.
- Git preview deployments run migration checks in dry-run mode; no migrations were applied by deployments 2215–2217.

## Management shipping-settings repair

Root cause found in `management/index.html`: `loadShippingMethods()` was invoked during initial page load before a verified admin session existed. The RPC therefore fell back to the public API key/anon role and could return permission denied even though authenticated execution was granted.

Fix:
- Removed the unauthenticated page-load call.
- Call `loadShippingMethods()` only from `enterApp()`, after `/auth/v1/user` confirms `app_metadata.dokanto_role = platform_admin` and the management stores load.
- Kept `management/index.html` and `build/management/index.html` identical.
- Changed the catch message from “server migration is not installed” to the accurate “loading shipping settings failed”.

Database read-only verification:
- `management_get_shipping_methods()` and `management_set_shipping_methods(jsonb)` are executable by `authenticated`; anon does not have execution.
- `platform_shipping_settings` exists and has its singleton row. All six shipping switches are currently true.
- `store_public_features` exists with RLS enabled and no direct policies; it currently has no rows. Management writes must remain through the SECURITY DEFINER RPCs.

Actual login and toggle-save testing still requires an authorized platform-admin session; it has not been claimed as passed.

## Build synchronization

- `build/index.html` was 79,210 bytes while root `index.html` was 81,063 bytes and differed from line 726 onward, including the cheque due-date control and payment submit label.
- Synced `build/index.html` exactly to root `index.html`.
- `build/seller/index.html` matches `seller/index.html`.
- `build/management/index.html` matches `management/index.html`.
- Independent test deployment 1179 contains the three current build entrypoints and is ready/live.

## Applied migration checksum repair

The live ledger records checksum
`b3f5d080b7e60a37a33ac9bdc9ae816aa60cbe5deb947f0e0f4093afa3b2c6e0`
for `20261229040000_enable_token_verified_guest_payment.sql`.

The branch file had acquired two SQL comments and a final newline after the migration was applied. Removing only those additions restored the exact original 281-byte SQL and the ledger checksum. The original three GRANT statements were preserved. Do not edit this applied migration again; put any future SQL change in a new migration.

Git preview 2215 completed successfully after this restoration. The previous `migration_changed` error is resolved.

## Migration-ledger reconciliation

The live ledger currently reports 14 applied entries. The branch contains 25 migration files. Two ledger entries have no matching file in the current branch:
- `20261228121600_finance_permissions_and_capabilities.sql`
- `20261228130000_seller_receipt_upload_toggle.sql`

Recover their exact source/checksum or document their provenance before treating the repository as a reproducible migration history.

The latest preview reports 13 pending files:
- `20261226130000_harden_cart_reservation_lock_order.sql`
- `20261226150000_disable_unbound_cart_reservations.sql`
- `20261226230000_guest_order_status_v2.sql`
- `20261227100000_guest_cart_reservation_5_minutes.sql`
- `20261227130000_payment_parts_cheques_credit_ledger.sql`
- `20261227140000_payment_parts_cheques_credit_ledger.sql`
- `20261227150000_remove_credit_sms_otp.sql`
- `20261227160000_grant_public_store_list.sql`
- `20261227170000_guest_checkout_fulfillment_options.sql`
- `20261227180000_platform_management_and_public_features.sql`
- `20261227200000_platform_ads_subscriptions_reporting.sql`
- `20261227210000_harden_guest_cart_reservation_lock_order.sql`
- `20261229005000_reconcile_receipt_upload_toggle.sql`

Do not apply these as one batch. Several are explicitly archived no-ops or prepared-only, two finance alternatives conflict, the ads/subscriptions migration says “Prepare only”, and the management feature objects already exist from later applied repair migrations. The current schema and live function definitions must be compared before any pending migration is run. No pending migration was applied during this audit.

## Next steps

1. On the independent test site, sign in with the authorized platform-admin account and verify shipping settings load without permission errors; toggle one method, save, refresh, and verify persistence.
2. Recover the two missing applied migration sources and reconcile the complete ledger.
3. Review each pending migration against the live schema and frontend RPC usage; preserve the whole-Toman finance schema and SMS/OTP product cancellation.
4. Run only individually reviewed, necessary migrations after explicit approval.
5. Execute the end-to-end acceptance plan in `docs/08-final-acceptance-test-plan.md` using test data.
6. Keep production unchanged until the test matrix passes and a separate production release is approved.
