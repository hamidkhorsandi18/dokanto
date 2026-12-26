-- DOKANTO: payment parts, cheque records, and store credit ledger
-- Amounts are stored in TOMAN. This migration is additive; it does not alter applied migrations.
-- Writes are intentionally reserved for SECURITY DEFINER server functions added in a later step.

CREATE TABLE IF NOT EXISTS public.order_payment_parts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE RESTRICT,
  method text NOT NULL CHECK (method IN ('transfer', 'cheque', 'store_credit')),
  amount numeric(14,2) NOT NULL CHECK (amount > 0),
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'submitted', 'approved', 'rejected', 'due', 'settled', 'cancelled')),
  idempotency_key uuid NOT NULL,
  approved_by uuid NULL REFERENCES auth.users(id) ON DELETE SET NULL,
  approved_at timestamptz NULL,
  review_note text NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT order_payment_parts_order_idempotency_key UNIQUE (order_id, idempotency_key),
  CONSTRAINT order_payment_parts_approval_consistency CHECK (
    (status IN ('approved', 'settled') AND approved_at IS NOT NULL)
    OR (status NOT IN ('approved', 'settled') AND approved_at IS NULL)
  )
);

CREATE INDEX IF NOT EXISTS idx_order_payment_parts_order_id
  ON public.order_payment_parts(order_id);
CREATE INDEX IF NOT EXISTS idx_order_payment_parts_store_status
  ON public.order_payment_parts(store_id, status);

ALTER TABLE public.order_payment_receipts
  ADD COLUMN IF NOT EXISTS payment_part_id uuid NULL
  REFERENCES public.order_payment_parts(id) ON DELETE RESTRICT;

CREATE INDEX IF NOT EXISTS idx_order_payment_receipts_payment_part_id
  ON public.order_payment_receipts(payment_part_id);

CREATE TABLE IF NOT EXISTS public.order_cheques (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_part_id uuid NOT NULL UNIQUE
    REFERENCES public.order_payment_parts(id) ON DELETE RESTRICT,
  sayad_id text NOT NULL,
  due_date date NOT NULL,
  issuer_name text NULL,
  status text NOT NULL DEFAULT 'submitted'
    CHECK (status IN ('submitted', 'accepted', 'due', 'cleared', 'bounced', 'rejected', 'cancelled')),
  accepted_by uuid NULL REFERENCES auth.users(id) ON DELETE SET NULL,
  accepted_at timestamptz NULL,
  cleared_at timestamptz NULL,
  bounced_at timestamptz NULL,
  review_note text NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT order_cheques_sayad_id_nonempty CHECK (length(trim(sayad_id)) > 0)
);

CREATE INDEX IF NOT EXISTS idx_order_cheques_status_due_date
  ON public.order_cheques(status, due_date);

CREATE TABLE IF NOT EXISTS public.store_credit_accounts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE RESTRICT,
  customer_id uuid NULL REFERENCES auth.users(id) ON DELETE SET NULL,
  customer_phone text NOT NULL,
  customer_name text NOT NULL,
  credit_limit numeric(14,2) NOT NULL DEFAULT 0 CHECK (credit_limit >= 0),
  is_active boolean NOT NULL DEFAULT false,
  approved_by uuid NULL REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT store_credit_accounts_store_phone_unique UNIQUE (store_id, customer_phone),
  CONSTRAINT store_credit_accounts_phone_nonempty CHECK (length(trim(customer_phone)) >= 5),
  CONSTRAINT store_credit_accounts_name_nonempty CHECK (length(trim(customer_name)) >= 2)
);

CREATE INDEX IF NOT EXISTS idx_store_credit_accounts_store_active
  ON public.store_credit_accounts(store_id, is_active);

CREATE TABLE IF NOT EXISTS public.store_credit_ledger (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL REFERENCES public.store_credit_accounts(id) ON DELETE RESTRICT,
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE RESTRICT,
  order_id uuid NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  payment_part_id uuid NULL REFERENCES public.order_payment_parts(id) ON DELETE RESTRICT,
  entry_type text NOT NULL
    CHECK (entry_type IN ('charge', 'repayment', 'credit_adjustment', 'debit_adjustment', 'reversal')),
  amount numeric(14,2) NOT NULL CHECK (amount > 0),
  direction text NOT NULL CHECK (direction IN ('debit', 'credit')),
  due_date date NULL,
  idempotency_key uuid NOT NULL,
  reference_entry_id uuid NULL REFERENCES public.store_credit_ledger(id) ON DELETE RESTRICT,
  created_by uuid NULL REFERENCES auth.users(id) ON DELETE SET NULL,
  note text NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT store_credit_ledger_account_idempotency_unique UNIQUE (account_id, idempotency_key)
);

CREATE INDEX IF NOT EXISTS idx_store_credit_ledger_account_created
  ON public.store_credit_ledger(account_id, created_at);
CREATE INDEX IF NOT EXISTS idx_store_credit_ledger_store_created
  ON public.store_credit_ledger(store_id, created_at);
CREATE INDEX IF NOT EXISTS idx_store_credit_ledger_order_id
  ON public.store_credit_ledger(order_id);

ALTER TABLE public.order_payment_parts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_cheques ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.store_credit_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.store_credit_ledger ENABLE ROW LEVEL SECURITY;

CREATE POLICY order_payment_parts_owner_select
  ON public.order_payment_parts FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.stores s
    WHERE s.id = order_payment_parts.store_id AND s.owner_id = (SELECT auth.uid())
  ));

CREATE POLICY order_cheques_owner_select
  ON public.order_cheques FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.order_payment_parts pp
    JOIN public.stores s ON s.id = pp.store_id
    WHERE pp.id = order_cheques.payment_part_id AND s.owner_id = (SELECT auth.uid())
  ));

CREATE POLICY store_credit_accounts_owner_select
  ON public.store_credit_accounts FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.stores s
    WHERE s.id = store_credit_accounts.store_id AND s.owner_id = (SELECT auth.uid())
  ));

CREATE POLICY store_credit_ledger_owner_select
  ON public.store_credit_ledger FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.stores s
    WHERE s.id = store_credit_ledger.store_id AND s.owner_id = (SELECT auth.uid())
  ));

COMMENT ON TABLE public.order_payment_parts IS
  'Payment components for an order. Amounts are stored in toman. Writes must go through secure server functions.';
COMMENT ON TABLE public.order_cheques IS
  'Sayad cheque details linked to a cheque payment component.';
COMMENT ON TABLE public.store_credit_accounts IS
  'Per-store customer credit account. Balance is derived from the append-only ledger.';
COMMENT ON TABLE public.store_credit_ledger IS
  'Append-only store credit ledger. Never update/delete entries; use reversal entries.';
