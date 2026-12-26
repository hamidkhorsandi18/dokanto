-- Allow each seller to control whether exact stock counts are shown publicly.
ALTER TABLE public.stores
  ADD COLUMN IF NOT EXISTS show_stock boolean NOT NULL DEFAULT true;

-- Expose only this non-sensitive display preference for active storefronts.
CREATE OR REPLACE VIEW public.public_store_display_settings AS
SELECT s.id, s.show_stock
FROM public.stores AS s
WHERE s.is_active IS TRUE;

GRANT SELECT ON public.public_store_display_settings TO anon, authenticated;
