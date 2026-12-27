# DOKANTO — SMS and Credit OTP Removal Decision

Date: 2026-12-27
Status: CANCELLED by product decision. This document is retained as an audit record; none of its SMS/OTP requirements are active.

## Final product decision

Dokanto will not use an SMS service for customer or seller messaging.

Remove from the product:
- SMS OTP / phone verification for credit purchases.
- SMS notifications for order creation, order status, credit requests, approvals, rejections, or any other event.
- Management controls, seller controls, settings, workflows, costs, and reporting that exist only to enable Dokanto SMS sending.

## Credit purchase rules that remain

- Sellers may enable or disable credit purchases for their own stores.
- A customer must already be registered in that store's credit ledger.
- The seller sets the customer's credit limit and can suspend future credit purchases without deleting the account history.
- The seller separately approves or rejects each credit purchase request.
- OTP or SMS verification is not required.
- No debt is recorded until the seller approves the credit purchase.
- Rejection retains the order history and releases reserved stock; it does not create a debt.

## Scope boundary

This decision removes Dokanto's SMS features. It does not remove:
- Seller/customer login and ordinary account authentication.
- Store credit accounts, credit limits, ledger history, repayments, or credit order approval.
- Non-SMS in-app or on-screen order information.

## Technical cleanup status

The live database was observed to contain SMS-only objects:
- `public.credit_phone_otp_challenges`
- `public.dokanto_platform_settings.credit_sms_auth_enabled`
- `public.store_credit_accounts.phone_verified_at`

These objects have not yet been removed. Before dropping them, reconcile the migration-history mismatch, inspect dependencies and data-retention implications, then prepare a new reviewed migration. Do not edit or replay an applied migration. The currently deployed customer and seller front-end files inspected on this branch contain no SMS/OTP workflow references.

## Provider account

No SMS has been sent through Dokanto and no SMS charge has been incurred in the last recorded provider check. Do not configure credentials, request paid service, send messages, or incur charges for Dokanto.

## Safety boundary

Keep changes on `hamidkhorsandi18-patch-1`. Do not change `main`, production, or the Arianet account's unrelated shared SMS product settings as part of this Dokanto feature removal.
