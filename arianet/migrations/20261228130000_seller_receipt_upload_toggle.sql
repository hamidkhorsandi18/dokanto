-- DOKANTO: seller-controlled customer transfer receipt upload switch.
-- Existing stores remain enabled by default for backward compatibility.
ALTER TABLE public.stores
  ADD COLUMN IF NOT EXISTS allow_receipt_upload boolean NOT NULL DEFAULT true;

-- Expose this single public checkout capability for active storefronts.
-- Keep existing view columns in their current order and append the new flag.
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
