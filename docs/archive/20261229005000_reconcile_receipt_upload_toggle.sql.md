# Archived duplicate migration

This migration is intentionally a no-op. Its schema changes are already included in the applied `20261229050000_repair_platform_management_controls.sql` migration. Replaying the old view definition is unnecessary and risks changing the live view contract.

Original SQL retained verbatim:

```sql
-- Reconcile the seller-controlled transfer receipt upload setting.
-- Preserve the complete public store settings contract from the latest repair migration.
ALTER TABLE public.stores
  ADD COLUMN IF NOT EXISTS allow_receipt_upload boolean NOT NULL DEFAULT true;

CREATE OR REPLACE VIEW public.public_store_display_settings AS
SELECT
  s.id,s.show_stock,s.accepts_cash,s.accepts_credit,s.accepts_cheque,s.accepts_store_pickup,
  coalesce(s.allow_receipt_upload,true) AS allow_receipt_upload,
  coalesce(f.show_phone_button,false) AS show_phone_button,
  coalesce(f.show_whatsapp_button,false) AS show_whatsapp_button,
  coalesce(f.ads_enabled,false) AS ads_enabled,
  CASE WHEN coalesce(f.show_phone_button,false) OR coalesce(f.show_whatsapp_button,false)
    THEN s.phone ELSE NULL END AS public_phone,
  coalesce(g.shipping_address_enabled,false) AS shipping_address_enabled,
  coalesce(g.shipping_courier_enabled,false) AS shipping_courier_enabled,
  coalesce(g.shipping_dokanto_fleet_enabled,false) AS shipping_dokanto_fleet_enabled,
  coalesce(g.shipping_post_enabled,false) AS shipping_post_enabled,
  coalesce(g.shipping_tipax_enabled,false) AS shipping_tipax_enabled,
  coalesce(g.shipping_pickup_enabled,false) AS shipping_pickup_enabled
FROM public.stores s
CROSS JOIN public.platform_shipping_settings g
LEFT JOIN public.store_public_features f ON f.store_id=s.id
WHERE s.is_active IS TRUE;

GRANT SELECT ON public.public_store_display_settings TO anon,authenticated;

```
