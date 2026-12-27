# DOKANTO — Secure Payment Functions Implementation Plan

Status: implementation plan updated after a read-only live database inspection on 2026-12-27. The live database already contains `public.create_guest_payment_parts_v1`; its complete definition and behavior still require focused review and tests. No database, deployed function, site, or production branch was changed in this work session.

## Verified current state (2026-12-27)

- Arianet project: `221837893110`, region `iran-1`, plan `starter`.
- The project currently lists two Edge Functions: `hello` and `submit-payment-receipt`.
- The deployed source of `submit-payment-receipt` is still a Hello World example (version 1); it does not process payment receipts.
- The test branch currently contains only `arianet/functions/hello/index.ts`; there is no payment-function source directory yet.
- The database contains `order_payment_parts`, `order_cheques`, `store_credit_accounts`, and `store_credit_ledger`.
- A read-only live function inventory also found `public.create_guest_payment_parts_v1(p_tracking_token uuid, p_phone text, p_request_id uuid, p_parts jsonb) RETURNS jsonb`, SECURITY DEFINER. This supersedes the earlier assumption that Function 1 still needed to be written. Do not create a duplicate function; inspect and test this existing function first.
- The same function inventory did not show a function named `review_order_payment_part`; the seller review function remains unverified/not found in the returned inventory.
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

### Function 1 — review existing `create_guest_payment_parts_v1` (do not duplicate)

The live database already has this function. Next work is to obtain and review its complete definition, compare it against every invariant below, then run controlled tests in a safe test context. The current inventory output was truncated, so the complete body has not yet been verified. The branch has no matching SQL migration/source file for this live function yet; reconcile and preserve its source before any future deployment.

Review points include: exact sum against `orders.final_amount`, canonical payload idempotency, phone/tracking-token checks, transfer receipt path validation, cheque details, credit account locking and overdue-debt blocking, and the seller-approval boundary for creating credit ledger debt.

### Function 2 — create_order_payment_parts (legacy planned name; do not implement if it duplicates the live function)

Do not create this under a second name until the existing function has been reviewed and proven insufficient. If it already meets requirements, retain it and add only missing tests or narrowly scoped corrections after approval.

### Function 3 — review_order_payment_part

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
- Insert all payment components, cheque details, and transfer-receipt metadata in one database transaction.
- For a store-credit component, create a locked, expiring credit reservation; do **not** create a debt/ledger charge at submission time. The product rule is that credit debt is created only after the seller approves that specific order.
- Enforce the credit limit against the ledger balance plus all active reservations for that account.
- Reject new credit use while an overdue balance remains unresolved. The overdue calculation must account for repayments so a fully repaid overdue charge does not block a customer forever.
- Return stable part IDs and an idempotent result for safe retries.

Required supporting records:
- Add a request-idempotency record keyed by (order_id, request_id), storing the canonical payload and result. This avoids trying to reuse one idempotency key across multiple payment-part rows.
- Add a store-credit reservation record keyed to the account/order/payment part, with amount, due date, status, expiry, and request idempotency linkage. Seller approval converts the reservation into one append-only ledger charge in the review function; rejection/cancellation releases it.

Important: do not implement a function that creates the payment parts in separate client calls; partial writes could leave an order with inconsistent totals. Do not write a credit-ledger charge before seller approval.

### Function 2 — review_order_payment_part

- Require an authenticated store owner.
- On approval of a store-credit component, atomically consume its active reservation and create exactly one ledger charge; on rejection, release the reservation without creating debt.
- On approval/rejection of transfer or cheque components, update the linked receipt/cheque and payment-part state consistently.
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

## نسخه دوم گردش پرداخت ترکیبی (شاخه آزمایشی)

فایل پیاده‌سازی جدید:
- `arianet/migrations/20261227190000_secure_guest_payment_workflow_v2.sql`
- `arianet/tests/payment_workflow_v2_test.sql`

این نسخه در شاخه آزمایشی کدنویسی شده و شامل ثبت دقیق مجموع روش‌ها، idempotency سطح درخواست، ثبت رسید در فضای خصوصی، بررسی فروشنده، وضعیت وصول چک، رزرو ۲۴ ساعته اعتبار، جلوگیری از خرید اعتباری با بدهی سررسیدگذشته، دفتر بدهی و تخصیص بازپرداخت به بدهی‌ها است. لغو سفارش، رزرو را آزاد و اسناد اعتبار و بازپرداخت مرتبط را با سند برگشت خنثی می‌کند.

رابط مشتری و فروشنده نیز به توابع جدید متصل شده است. مشاهده رسید فروشنده از طریق Edge Function مالکیت‌سنجی‌شده و لینک موقت انجام می‌شود.

**وضعیت فعال‌سازی:** migration هنوز روی دیتابیس اجرا نشده، Edge Functionهای جدید هنوز deploy نشده‌اند و تست SQL نیز اجرا نشده است. secret موجود پروژه با نام `DOKANTO_STORAGE_SECRET_KEY` در کد جدید به‌عنوان fallback برای `DOKANTO_SERVICE_ROLE_KEY` پشتیبانی شده است. مقدار secret در HTML یا چت قرار نمی‌گیرد.

برای فعال‌سازی باید ابتدا اجرای migrationها روی دیتابیس آزمایشی با تأیید صریح انجام شود؛ سپس Edge Functionها deploy و تست شوند. فایل تست فقط برای اجرای دستی در دیتابیس آزمایشی است و در پایان `ROLLBACK` می‌کند.
