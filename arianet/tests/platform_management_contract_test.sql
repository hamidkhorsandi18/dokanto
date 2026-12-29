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
    'management_get_overview()',
    'seller_get_store_subscription_v1(uuid)',
    'seller_get_finance_capabilities_v1(uuid)',
    'seller_get_sales_report_v1(uuid,integer)',
    'management_list_complaints()',
    'management_set_complaint_status(uuid,text,text)',
    'management_list_discount_codes()',
    'management_save_discount_code(uuid,uuid,text,text,numeric,numeric,numeric,integer,timestamptz,timestamptz,boolean)'
  ];
BEGIN
  IF to_regclass('public.platform_ads') IS NULL
     OR to_regclass('public.platform_ad_stores') IS NULL
     OR to_regclass('public.store_subscriptions') IS NULL
     OR to_regclass('public.platform_ad_events') IS NULL
     OR to_regclass('public.store_complaints') IS NULL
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
  ) OR NOT (
    SELECT c.relrowsecurity
    FROM pg_class c
    WHERE c.oid = 'public.platform_ad_events'::regclass
  ) OR NOT (
    SELECT c.relrowsecurity
    FROM pg_class c
    WHERE c.oid = 'public.store_complaints'::regclass
  ) THEN
    RAISE EXCEPTION 'RLS must be enabled on all private platform tables';
  END IF;

  IF has_table_privilege('anon','public.platform_ads','SELECT')
     OR has_table_privilege('authenticated','public.platform_ads','SELECT')
     OR has_table_privilege('anon','public.platform_ad_stores','SELECT')
     OR has_table_privilege('authenticated','public.platform_ad_stores','SELECT')
     OR has_table_privilege('anon','public.store_subscriptions','SELECT')
     OR has_table_privilege('authenticated','public.store_subscriptions','SELECT')
     OR has_table_privilege('anon','public.platform_ad_events','SELECT')
     OR has_table_privilege('authenticated','public.platform_ad_events','SELECT')
     OR has_table_privilege('anon','public.store_complaints','SELECT')
     OR has_table_privilege('authenticated','public.store_complaints','SELECT') THEN
    RAISE EXCEPTION 'Private platform tables must not be directly readable';
  END IF;

  IF NOT has_table_privilege('anon','public.public_store_ads','SELECT')
     OR NOT has_table_privilege('authenticated','public.public_store_ads','SELECT') THEN
    RAISE EXCEPTION 'The storefront ad view must be readable by public roles';
  END IF;

  IF to_regprocedure('public.submit_guest_order_complaint_v1(uuid,text,text,uuid)') IS NULL THEN
    RAISE EXCEPTION 'Guest complaint submission function is missing';
  END IF;
  IF NOT (
    SELECT p.prosecdef
    FROM pg_proc p
    WHERE p.oid = to_regprocedure('public.submit_guest_order_complaint_v1(uuid,text,text,uuid)')
  ) OR NOT has_function_privilege('anon','public.submit_guest_order_complaint_v1(uuid,text,text,uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'Guest complaint RPC must be SECURITY DEFINER and callable by guests';
  END IF;

  IF NOT (
    SELECT p.prosecdef
    FROM pg_proc p
    WHERE p.oid = to_regprocedure('public.record_public_ad_event(uuid,uuid,text,uuid)')
  ) THEN
    RAISE EXCEPTION 'Public ad event RPC must be SECURITY DEFINER';
  END IF;

  IF position('pg_advisory_xact_lock' IN pg_get_functiondef('public.submit_guest_order_complaint_v1(uuid,text,text,uuid)'::regprocedure)) = 0
     OR position('v_recent_count >= 3' IN pg_get_functiondef('public.submit_guest_order_complaint_v1(uuid,text,text,uuid)'::regprocedure)) = 0 THEN
    RAISE EXCEPTION 'Complaint RPC must serialize and rate-limit submissions';
  END IF;

  IF to_regprocedure('public.record_public_ad_event(uuid,uuid,text,uuid)') IS NULL THEN
    RAISE EXCEPTION 'Public ad event function is missing';
  END IF;
  IF NOT has_function_privilege('anon','public.record_public_ad_event(uuid,uuid,text,uuid)','EXECUTE')
     OR NOT has_function_privilege('authenticated','public.record_public_ad_event(uuid,uuid,text,uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'Storefront roles must be able to record permitted ad events';
  END IF;

  IF position('ads_enabled' IN pg_get_viewdef('public.public_store_ads'::regclass, true)) = 0
     OR position('ends_at' IN pg_get_viewdef('public.public_store_ads'::regclass, true)) = 0 THEN
    RAISE EXCEPTION 'Public ad view must enforce store feature and schedule conditions';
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
