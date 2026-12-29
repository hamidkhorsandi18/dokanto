-- DOKANTO: minimal live-schema repair for customer checkout payment options.
-- Run manually in Arianet SQL Editor only after reviewing this exact scope.
-- This does not alter stores data, payment records, or RLS policies.

BEGIN;

CREATE OR REPLACE VIEW public.public_store_display_settings AS
SELECT
  s.id,
  s.show_stock,
  s.accepts_cash,
  s.accepts_credit,
  s.accepts_cheque,
  s.accepts_store_pickup
FROM public.stores AS s
WHERE s.is_active IS TRUE;

GRANT SELECT ON public.public_store_display_settings TO anon, authenticated;

-- The existing owner-only SELECT RLS policy remains the row filter.
-- This grants the SQL table privilege required before that policy can apply.
GRANT SELECT ON TABLE public.order_payment_parts TO authenticated;

COMMIT;
