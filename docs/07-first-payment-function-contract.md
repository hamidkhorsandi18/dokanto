# DOKANTO — First Payment Function: Verified Integration Gaps

Date: 2026-12-27
Status: read-only investigation and implementation contract only. No deployed code, database schema, storage policy, or website was changed.

## Repository and live project findings

- Repository: `hamidkhorsandi18/dokanto`; work branch: `hamidkhorsandi18-patch-1`; production branch: `main`.
- Arianet project `221837893110`, region `iran-1`, is active on the Starter plan.
- Arianet reports two deployed functions, `hello` and `submit-payment-receipt`, both with JWT verification enabled. The deployed source previously inspected for `submit-payment-receipt` is still a Hello World placeholder, not payment processing.
- Current connected repository layout has the customer page at `build/index.html` and seller page at `seller/index.html`. There is no `customer/index.html` in the test branch.
- Current customer checkout calls `create_guest_order_v5` and returns a tracking token. It does not render payment-part selection, upload a receipt, or call a payment function.
- The customer tracking display currently understands only the legacy order-level payment statuses `pending`, `submitted`, `paid`, and `rejected`.
- Private bucket `dokanto-receipts` exists. Inspection of `storage.objects` showed no INSERT/SELECT/UPDATE/DELETE policies for this bucket. Existing storage policies are for `dokanto-products` only. Therefore a customer-side receipt upload flow is not yet authorized by the current storage policy set.
- The finance tables exist and have RLS enabled with store-owner SELECT policies. They have no client write policies, which is consistent with server-only writes.
- `orders.final_amount` is `numeric(12,2)`; `order_payment_parts.amount` and the store-credit ledger use whole-Toman `numeric(14,0)`. The function must reject any order final amount that is not an integer number of Tomans before comparing totals.
- `order_payment_receipts.amount` is `numeric(14,2)`; write whole-Toman amounts only.
- The two finance schema migrations at 13:00 and 14:00 both remain in the test branch. The live schema matches the 13:00 whole-Toman definitions, but the migration history did not list either as applied. The 14:00 migration is not safe to replay as-is: it has different numeric definitions and creates policies without `DROP POLICY IF EXISTS`. Do not deploy the branch or run migrations until migration history is reconciled.

## Consequence

Do not create a browser-facing payment-part function that trusts an arbitrary receipt path. The private upload must be authorized and bound to the verified order/customer before its path is accepted. The customer page currently has no payment UI, so adding only a server function would not complete a usable flow.

## Safe implementation sequence

1. Reconcile the manually applied 13:00 finance schema with Arianet migration history. Preserve the live whole-Toman schema; do not replay the conflicting 14:00 migration.
2. Define private receipt upload authorization for guest customers. The upload object path must be generated server-side and scoped to a verified order/payment request; the bucket remains private. Store owners should receive only short-lived authorized access, not public URLs.
3. Add a request-level idempotency record (or an equally strong, tested mechanism) because the current unique key on `order_payment_parts` is per order and cannot by itself represent a multi-part request payload. Reusing a request ID with a different payload must fail.
4. Implement one atomic database transaction that validates tracking token + normalized phone, locks the order, validates whole-Toman amounts and exact sum, validates same-store credit account and available limit, inserts all parts/cheque/receipt metadata, and writes one credit-ledger charge.
5. Add a JWT-verified Edge Function wrapper. Never place the service-role key in browser code; use server-side environment secrets only.
6. Connect the customer page to payment-part selection and private upload, then connect seller review UI to owner-authorized review functions.
7. Test exact sum, short/over sum, fractional amount, wrong phone/token, cross-store account, insufficient credit, duplicate request, changed-payload retry, private object access, and seller ownership before any deployment.

## Proposed first-function contract

The first customer-facing operation should be a single request for all payment components, not one request per component:

- `p_tracking_token`: the order's unguessable tracking UUID.
- `p_customer_phone`: phone entered for the order; compare after a single documented normalization routine against `orders.customer_phone`.
- `p_request_id`: UUID stable across retries of the same payload.
- `p_parts`: JSON array of complete components. Each component has `method` and positive whole-Toman `amount`; transfer includes a server-issued private receipt object path, cheque includes Sayad ID and due date, and store credit identifies no arbitrary account ID (the server resolves the account from the verified order store and customer phone).

The function must return the same result for an identical retry and reject a reused request ID with a changed payload. It must not mark the order paid merely because parts were submitted; seller review and cheque clearing rules remain separate.

## Explicit non-actions

- No database changes or SQL execution.
- No function deployment or source replacement.
- No website deployment.
- No change to `main` or the production site.
