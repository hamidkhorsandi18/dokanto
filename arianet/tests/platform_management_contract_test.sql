-- Read-only contract checks for 20261227200000_platform_ads_subscriptions_reporting.sql.
-- Run only after the prerequisite and this migration have been applied.
-- No application rows are inserted or modified.

BEGIN;

DO $test$
DECLARE
  v_name text;
  v_functions text[] := ARRAY[
    'management_list_ads()',
    'management_save_ad(uuid,text,text,text,timestamptz,timestamptz,boolean,uuid[])',
    'management_list_subscriptions()',
    'management_set_store_subscription(uuid,text,numeric,timestamptz,timestamptz,text,text)',
    'management_get_overview()'
  ];
BEGIN
  IF to_regclass('public.platform_ads') IS NULL
     OR to_regclass('public.platform_ad_stores') IS NULL
     OR to_regclass('public.store_subscriptions') IS NULL
     OR to_regclass('public.public_store_ads') IS NULL THEN
    RAISE EXCEPTION 'Platform management tables or public ad view are missing';
  END IF;

  IF NOT (
    SELECT c.relrowsecurity
    FROM pg_class c
    WHERE c.oid = 'public.platform_ads'::regclass
  ) OR NOT (
    SELECT c.relrowsecurity
    FROM pg_class c
    WHERE c.oid = 'public.platform_ad_stores'::regclass
  ) OR NOT (
    SELECT c.relrowsecurity
    FROM pg_class c
    WHERE c.oid = 'public.store_subscriptions'::regclass
  ) THEN
    RAISE EXCEPTION 'RLS must be enabled on all private platform tables';
  END IF;

  IF has_table_privilege('anon','public.platform_ads','SELECT')
     OR has_table_privilege('authenticated','public.platform_ads','SELECT')
     OR has_table_privilege('anon','public.platform_ad_stores','SELECT')
     OR has_table_privilege('authenticated','public.platform_ad_stores','SELECT')
     OR has_table_privilege('anon','public.store_subscriptions','SELECT')
     OR has_table_privilege('authenticated','public.store_subscriptions','SELECT') THEN
    RAISE EXCEPTION 'Private platform tables must not be directly readable';
  END IF;

  IF NOT has_table_privilege('anon','public.public_store_ads','SELECT')
     OR NOT has_table_privilege('authenticated','public.public_store_ads','SELECT') THEN
    RAISE EXCEPTION 'The storefront ad view must be readable by public roles';
  END IF;

  FOREACH v_name IN ARRAY v_functions LOOP
    IF to_regprocedure('public.' || v_name) IS NULL THEN
      RAISE EXCEPTION 'Required management function is missing: %', v_name;
    END IF;
    IF NOT (
      SELECT p.prosecdef
      FROM pg_proc p
      WHERE p.oid = to_regprocedure('public.' || v_name)
    ) THEN
      RAISE EXCEPTION 'Management function must be SECURITY DEFINER: %', v_name;
    END IF;
    IF has_function_privilege('anon','public.' || v_name,'EXECUTE') THEN
      RAISE EXCEPTION 'Anonymous role must not execute management function: %', v_name;
    END IF;
    IF NOT has_function_privilege('authenticated','public.' || v_name,'EXECUTE') THEN
      RAISE EXCEPTION 'Authenticated role must be able to call the guarded function: %', v_name;
    END IF;
  END LOOP;
END;
$test$;

ROLLBACK;
