# DOKANTO — Secure Payment Functions Implementation Plan

Status: implementation planning only. No database, deployed function, site, or production branch was changed by this document.

## Verified current state (2026-12-27)

- Arianet project: `221837893110`, region `iran-1`, plan `starter`.
- The project currently lists two Edge Functions: `hello` and `submit-payment-receipt`.
- The deployed source of `submit-payment-receipt` is still a Hello World example (version 1); it does not process payment receipts.
- The test branch currently contains only `arianet/functions/hello/index.ts`; there is no payment-function source directory yet.
- The database contains `order_payment_parts`, `order_cheques`, `store_credit_accounts`, and `store_credit_ledger`.
- `order_payment_receipts.payment_part_id` exists and references `order_payment_parts(id)`.
- The four new finance tables have RLS enabled and owner SELECT policies. The intended write path is server-side functions; no client INSERT/UPDATE policy should be added casually.
- The live `orders` table stores totals as `numeric(12,2)`, while payment parts and the credit ledger use `numeric(14,0)`. The product decision is that currency is whole Toman. Function code must explicitly validate integer Toman values and compare safely to order totals.
- The two branch migrations `20261227130000_payment_parts_cheques_credit_ledger.sql` and `20261227140000_payment_parts_cheques_credit_ledger.sql` are not listed in Arianet's applied-migration history. The database schema matches the 13:00 version (whole Toman numeric(14,0)). Do not replay either migration without reconciling migration history first.

## Security and accounting invariants

1. Never trust an amount, store ID, order ID, customer name, or payment status supplied by the browser without checking it against database records.
2. Lock the target order row with `FOR UPDATE` while creating payment components.
3. Verify the order's store ID against the component's store ID in the same transaction.
4. All component amounts must be positive whole Tomans.
5. The sum of all active components for an order must equal `orders.final_amount` exactly. Reject partial or excess component sets unless the product flow explicitly supports a draft state that cannot be mistaken for submitted payment.
6. Enforce idempotency with the existing unique `(order_id, idempotency_key)` constraint and reject reuse of a key with a different payload.
7. A customer must prove control of the order using its high-entropy tracking token and a matching customer phone number before submitting payment details. Do not expose a write function that accepts only a guessable order UUID.
8. A store owner may review a payment only when `stores.owner_id = auth.uid()` for the order's store.
9. A transfer receipt must be stored in the private `dokanto-receipts` bucket. Store only its object path in the database; never create a public URL.
10. Store-credit use must lock the customer's store-specific account, verify it is active, calculate the balance from the ledger, enforce the credit limit, and write a single idempotent debit entry.
11. Cheque submission must store the Sayad identifier and due date; acceptance/rejection and clearing/bounce transitions must be performed only by the store owner.
12. Ledger history is append-only. Corrections use reversal entries, not UPDATE/DELETE.

## Implementation order

### Function 1 — create_order_payment_parts

Proposed input:
- `p_tracking_token uuid`
- `p_customer_phone text`
- `p_parts jsonb`
- `p_request_id uuid`

Responsibilities:
- Validate request shape and supported methods (`transfer`, `cheque`, `store_credit`).
- Find and lock the order using tracking token plus normalized phone.
- Reject cancelled orders and invalid/non-positive/fractional Toman amounts.
- Confirm each payment part is internally complete (transfer: receipt object path; cheque: Sayad ID and due date; credit: active approved account).
- Confirm total submitted components equal `orders.final_amount`.
- Validate that any credit account belongs to the same store and customer phone; enforce available credit under row lock.
- Insert all components, cheque details, receipt metadata and ledger charge in one database transaction.
- Return stable part IDs and an idempotent result for safe retries.

Important: do not implement a function that creates the payment parts in separate client calls; partial writes could leave an order with inconsistent totals.

### Function 2 — review_order_payment_part

- Require an authenticated store owner.
- Verify ownership through the order's actual store, not the caller-supplied store ID.
- Permit only valid transitions; record reviewer and timestamp.
- Update receipt and payment-part status consistently.
- Set order `payment_status = paid` only when the business rules say the full amount has been approved/settled. A cheque being accepted is not the same as being cleared.

### Function 3 — manage_store_credit_account and ledger operations

- Seller-only account activation/limit changes.
- Append-only repayment, adjustment, reversal and due-date operations.
- Every operation requires an idempotency key and a locked account row.

### Function 4 — private receipt upload and read policies

- Inspect current storage policies before adding any.
- Restrict upload paths to the order/payment-part scope and prevent overwriting another customer's object.
- Keep receipt objects private and provide short-lived signed access only to the authorized store owner.

## Required tests before any deployment

- Correct mixed payment sum succeeds.
- Sum lower or higher than final amount fails without writing any rows.
- Wrong phone or tracking token fails.
- Cross-store order/component/account linkage fails.
- Fractional or zero/negative amount fails.
- Reusing the same request ID and same payload returns the same result without duplicate ledger entries.
- Reusing the request ID with a different payload fails.
- Insufficient store credit fails and leaves no partial payment components.
- Customer cannot approve a payment or read another store's records.
- A store owner cannot review another store's payment.
- Private receipt cannot be fetched anonymously or by a different store.

## Deployment boundary

All implementation work must remain on branch `hamidkhorsandi18-patch-1`. Do not deploy or change `main`/the production site as part of this step. Before any deployment, reconcile the manually applied finance schema with Arianet's migration history and check the current deployment quota.
