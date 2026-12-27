# DOKANTO — Per-Store Credit SMS OTP Design

Date: 2026-12-27
Status: design only. No database, function, SMS account, website, or deployment was changed.

## Product rules

- The Dokanto management team controls SMS OTP availability independently for each store.
- A management-level platform switch remains the emergency/global gate. If the Arianet SMS account is unavailable or the platform switch is off, no store can send OTP.
- Management can enable or disable the SMS OTP feature for an individual store from that store's management page.
- Sellers cannot enable, disable, or bypass SMS OTP.
- The seller separately controls whether their store accepts credit purchases and approves/rejects each credit order.
- Credit purchases are limited to a customer already registered in that store's credit ledger, with a verified phone number and an active account/credit limit.
- OTP verification proves phone possession only. It never approves the credit order or creates a debt by itself.
- Turning SMS OTP off must not delete customer accounts, verification history, debts, or ledger entries.

## Required management experience

Management > Stores > Select store > Features / SMS:
- Credit purchase SMS verification: enabled / disabled.
- Display the platform SMS service status (available / pending approval / unavailable) as read-only.
- Display SMS usage and estimated cost for that store where reliable usage attribution is available.
- Record who changed the setting and when.

The setting must be written only through a management-authorized server function. Do not add a seller-side write policy or trust a browser-supplied role/store ID.

## Required server-side checks

Before sending an OTP:
1. Confirm the platform SMS service is approved and direct sending is enabled.
2. Confirm the global platform SMS switch is enabled.
3. Confirm the selected store's management-controlled SMS setting is enabled.
4. Confirm the store accepts credit purchases.
5. Resolve the customer account using the order's store and normalized phone; do not trust an arbitrary account ID from the browser.
6. Confirm the account is active, the phone is verified, and the account belongs to that store.
7. Apply resend cooldowns, per-phone/per-account/per-store/IP limits, and abuse protection.
8. Generate a cryptographically secure OTP, store only a keyed hash, set a short expiry, and enforce the maximum attempt count.
9. Send through the approved SMS provider from a server-side function. Never expose provider credentials in browser code.
10. Avoid logging OTP values or secrets.

Before verifying an OTP:
- Match the challenge to the same account, phone, store, and purpose.
- Reject expired, consumed, or attempt-exhausted challenges.
- Increment failed attempts atomically.
- Mark successful challenge verification atomically and bind it to the intended credit-order request.
- Prevent replay and prevent an OTP verified for one order from authorizing another order.
- Keep seller approval as a separate required step.

## Current database observations

- `store_credit_accounts.phone_verified_at` exists; NULL means the phone is not verified.
- `dokanto_platform_settings.credit_sms_auth_enabled` exists as a global platform switch and is currently false.
- `credit_phone_otp_challenges` exists with account, phone, purpose, hash, expiry, attempt counters, verified_at, and consumed_at; RLS is enabled and direct public/anon/authenticated privileges are revoked.
- The current schema does not yet provide a verified per-store management-controlled SMS enablement setting. This must be designed as a new additive migration after checking the live schema and migration history. Do not alter applied migrations.

## Arianet SMS provider constraint

The connected Arianet SMS API discovery currently exposes read-only operations (messages, lines, prices, application, reports, templates) and no send operation. The SMS application status was reported as pending_review and direct_send=false. Do not invent an endpoint, attempt a send, or incur SMS charges until Arianet approves the account and an actual send API is documented and available.

The last observed account tariff was 1,950 Rial (195 Toman) per message part. Multi-part SMS can cost more. No SMS has been sent and no sending charge has been incurred.

## Safe implementation sequence

1. Confirm the current live schema and Arianet applied migration history again before any schema change.
2. Define the per-store setting and management authorization path in an additive migration; do not execute it until reviewed.
3. Implement management-only set/read functions and audit fields.
4. Implement OTP request and verify functions with transactional rate limits, challenge binding, replay prevention, and no OTP leakage.
5. Integrate a documented, approved SMS send API through server-side secrets only.
6. Add management UI and per-store usage reporting.
7. Test all security, abuse, expiry, replay, cross-store, disabled-feature, and provider-failure cases in the test environment.
8. Only after tests and explicit approval consider deployment. Keep all work on `hamidkhorsandi18-patch-1`; never touch `main` or production in this phase.

## Explicit non-actions

- No SQL executed.
- No migration created or applied.
- No function code written or deployed.
- No SMS sent.
- No billing action.
- No production site or `main` branch change.
