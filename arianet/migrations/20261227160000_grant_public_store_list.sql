-- The storefront's store picker reads only this intentionally public view.
-- The view exposes public catalog identity fields, never owner or payment data.
-- Re-running the grant is safe and does not change rows or view definitions.
GRANT SELECT ON public.public_stores TO anon, authenticated;
