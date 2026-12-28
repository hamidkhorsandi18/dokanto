-- Reconcile the seller-controlled transfer receipt upload setting.
-- The column and public view were already applied manually; keep this migration idempotent.
ALTER TABLE public.stores
  ADD COLUMN IF NOT EXISTS allow_receipt_upload boolean NOT NULL DEFAULT true;

CREATE OR REPLACE VIEW public.public_store_display_settings AS
SELECT
  s.id,
  s.show_stock,
  s.accepts_cash,
  s.accepts_credit,
  s.accepts_cheque,
  s.accepts_store_pickup,
  s.allow_receipt_upload
FROM public.stores AS s
WHERE s.is_active IS TRUE;

GRANT SELECT ON public.public_store_display_settings TO anon, authenticated;
