-- DOKANTO: additive payment components, cheques and store-credit ledger.
-- Currency unit: toman. Monetary values are whole tomans.
-- No existing applied migration is modified.

BEGIN;

CREATE TABLE IF NOT EXISTS public.order_payment_parts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE RESTRICT,
  method text NOT NULL CHECK (method IN ('transfer', 'cheque', 'store_credit')),
  amount numeric(14,0) NOT NULL CHECK (amount > 0 AND amount = trunc(amount)),
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'submitted', 'approved', 'rejected', 'due', 'settled', 'cancelled')),
  idempotency_key uuid NOT NULL,
  approved_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  approved_at timestamptz,
  review_note text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT order_payment_parts_order_idempotency_unique UNIQUE (order_id, idempotency_key),
  CONSTRAINT order_payment_parts_approval_consistency CHECK (
    (status IN ('approved', 'settled') AND approved_at IS NOT NULL)
    OR status NOT IN ('approved', 'settled')
  )
);

CREATE INDEX IF NOT EXISTS idx_order_payment_parts_order_id
  ON public.order_payment_parts(order_id);
CREATE INDEX IF NOT EXISTS idx_order_payment_parts_store_status
  ON public.order_payment_parts(store_id, status);

ALTER TABLE public.order_payment_receipts
  ADD COLUMN IF NOT EXISTS payment_part_id uuid
  REFERENCES public.order_payment_parts(id) ON DELETE RESTRICT;

CREATE INDEX IF NOT EXISTS idx_order_payment_receipts_payment_part_id
  ON public.order_payment_receipts(payment_part_id)
  WHERE payment_part_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.order_cheques (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_part_id uuid NOT NULL UNIQUE
    REFERENCES public.order_payment_parts(id) ON DELETE RESTRICT,
  sayad_id text NOT NULL CHECK (length(trim(sayad_id)) BETWEEN 1 AND 64),
  due_date date NOT NULL,
  issuer_name text,
  status text NOT NULL DEFAULT 'submitted'
    CHECK (status IN ('submitted', 'accepted', 'due', 'cleared', 'bounced', 'rejected', 'cancelled')),
  accepted_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  accepted_at timestamptz,
  cleared_at timestamptz,
  bounced_at timestamptz,
  review_note text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT order_cheques_acceptance_consistency CHECK (
    (status IN ('accepted', 'due', 'cleared', 'bounced') AND accepted_at IS NOT NULL)
    OR status NOT IN ('accepted', 'due', 'cleared', 'bounced')
  )
);

CREATE INDEX IF NOT EXISTS idx_order_cheques_due_status
  ON public.order_cheques(due_date, status);

CREATE TABLE IF NOT EXISTS public.store_credit_accounts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE RESTRICT,
  customer_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  customer_phone text NOT NULL CHECK (length(trim(customer_phone)) >= 5),
  customer_name text NOT NULL CHECK (length(trim(customer_name)) >= 2),
  credit_limit numeric(14,0) NOT NULL DEFAULT 0
    CHECK (credit_limit >= 0 AND credit_limit = trunc(credit_limit)),
  is_active boolean NOT NULL DEFAULT false,
  approved_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT store_credit_accounts_store_phone_unique UNIQUE (store_id, customer_phone)
);

CREATE INDEX IF NOT EXISTS idx_store_credit_accounts_store_active
  ON public.store_credit_accounts(store_id, is_active);

CREATE TABLE IF NOT EXISTS public.store_credit_ledger (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL REFERENCES public.store_credit_accounts(id) ON DELETE RESTRICT,
  store_id uuid NOT NULL REFERENCES public.stores(id) ON DELETE RESTRICT,
  order_id uuid REFERENCES public.orders(id) ON DELETE RESTRICT,
  payment_part_id uuid REFERENCES public.order_payment_parts(id) ON DELETE RESTRICT,
  entry_type text NOT NULL
    CHECK (entry_type IN ('charge', 'repayment', 'credit_adjustment', 'debit_adjustment', 'reversal')),
  amount numeric(14,0) NOT NULL CHECK (amount > 0 AND amount = trunc(amount)),
  direction text NOT NULL CHECK (direction IN ('debit', 'credit')),
  due_date date,
  idempotency_key uuid NOT NULL,
  reference_entry_id uuid REFERENCES public.store_credit_ledger(id) ON DELETE RESTRICT,
  created_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  note text,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT store_credit_ledger_account_idempotency_unique UNIQUE (account_id, idempotency_key)
);

CREATE INDEX IF NOT EXISTS idx_store_credit_ledger_account_created
  ON public.store_credit_ledger(account_id, created_at);
CREATE INDEX IF NOT EXISTS idx_store_credit_ledger_store_created
  ON public.store_credit_ledger(store_id, created_at);
CREATE INDEX IF NOT EXISTS idx_store_credit_ledger_order_id
  ON public.store_credit_ledger(order_id)
  WHERE order_id IS NOT NULL;

ALTER TABLE public.order_payment_parts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_cheques ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.store_credit_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.store_credit_ledger ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS order_payment_parts_owner_select ON public.order_payment_parts;
CREATE POLICY order_payment_parts_owner_select
  ON public.order_payment_parts FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.stores s
    WHERE s.id = order_payment_parts.store_id AND s.owner_id = (SELECT auth.uid())
  ));

DROP POLICY IF EXISTS order_cheques_owner_select ON public.order_cheques;
CREATE POLICY order_cheques_owner_select
  ON public.order_cheques FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.order_payment_parts p
    JOIN public.stores s ON s.id = p.store_id
    WHERE p.id = order_cheques.payment_part_id AND s.owner_id = (SELECT auth.uid())
  ));

DROP POLICY IF EXISTS store_credit_accounts_owner_select ON public.store_credit_accounts;
CREATE POLICY store_credit_accounts_owner_select
  ON public.store_credit_accounts FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.stores s
    WHERE s.id = store_credit_accounts.store_id AND s.owner_id = (SELECT auth.uid())
  ));

DROP POLICY IF EXISTS store_credit_ledger_owner_select ON public.store_credit_ledger;
CREATE POLICY store_credit_ledger_owner_select
  ON public.store_credit_ledger FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.stores s
    WHERE s.id = store_credit_ledger.store_id AND s.owner_id = (SELECT auth.uid())
  ));

COMMENT ON TABLE public.order_payment_parts IS
  'Payment components for an order; amounts are whole tomans. Writes must go through secure server functions.';
COMMENT ON TABLE public.order_cheques IS
  'Manual Sayad cheque tracking linked to a cheque payment component.';
COMMENT ON TABLE public.store_credit_accounts IS
  'Per-store customer credit accounts; balances are derived from the append-only ledger.';
COMMENT ON TABLE public.store_credit_ledger IS
  'Append-only store credit ledger; amounts are whole tomans and corrections use reversal entries.';

COMMIT;
