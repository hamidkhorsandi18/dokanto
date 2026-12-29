-- Read-only contract checks for the admin-controlled public marketplace directory.
-- Run only after 20261228220000_public_marketplace_directory.sql has been applied.
-- No application rows are inserted or modified.
BEGIN;
DO $test$
DECLARE
  v_function regprocedure;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='stores' AND column_name='business_category'
  ) THEN
    RAISE EXCEPTION 'Store business_category column is missing';
  END IF;

  IF to_regclass('public.platform_marketplace_settings') IS NULL THEN
    RAISE EXCEPTION 'Marketplace settings table is missing';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid='public.platform_marketplace_settings'::regclass) THEN
    RAISE EXCEPTION 'Marketplace settings table must have RLS enabled';
  END IF;
  IF has_table_privilege('anon','public.platform_marketplace_settings','SELECT')
     OR has_table_privilege('authenticated','public.platform_marketplace_settings','SELECT') THEN
    RAISE EXCEPTION 'Marketplace settings must not be directly readable';
  END IF;

  FOREACH v_function IN ARRAY ARRAY[
    'public.management_get_marketplace_enabled()'::regprocedure,
    'public.management_set_marketplace_enabled(boolean)'::regprocedure
  ] LOOP
    IF NOT (SELECT prosecdef FROM pg_proc WHERE oid=v_function) THEN
      RAISE EXCEPTION 'Management marketplace RPC must be SECURITY DEFINER: %',v_function;
    END IF;
    IF has_function_privilege('anon',v_function,'EXECUTE')
       OR NOT has_function_privilege('authenticated',v_function,'EXECUTE') THEN
      RAISE EXCEPTION 'Management marketplace RPC grants are incorrect: %',v_function;
    END IF;
  END LOOP;

  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid='public.get_public_marketplace_stores(uuid)'::regprocedure) THEN
    RAISE EXCEPTION 'Public marketplace listing must be SECURITY DEFINER';
  END IF;
  IF NOT has_function_privilege('anon','public.get_public_marketplace_stores(uuid)','EXECUTE')
     OR NOT has_function_privilege('authenticated','public.get_public_marketplace_stores(uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'Public marketplace listing must be callable by storefront visitors';
  END IF;

  IF position('marketplace_enabled' IN pg_get_functiondef('public.get_public_marketplace_stores(uuid)'::regprocedure))=0
     OR position('is_active' IN pg_get_functiondef('public.get_public_marketplace_stores(uuid)'::regprocedure))=0 THEN
    RAISE EXCEPTION 'Public marketplace listing must check the global switch and active stores';
  END IF;
END;
$test$;
ROLLBACK;
