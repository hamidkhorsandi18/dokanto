-- DOKANTO: narrowly scoped seller finance access repair.
-- Review before execution in the Arianet SQL Editor.
-- This does not change payment/order rows or weaken existing RLS policies.

BEGIN;

-- The existing owner-only RLS policy remains responsible for limiting rows
-- to the authenticated owner of the selected store.
GRANT SELECT ON TABLE public.store_credit_accounts TO authenticated;

CREATE OR REPLACE FUNCTION public.seller_get_finance_capabilities_v1(
  p_store_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_user uuid := auth.uid();
  v_owner uuid;
  v_review regprocedure := to_regprocedure('public.review_order_payment_part_v1(uuid,text,text)');
  v_cheque regprocedure := to_regprocedure('public.mark_order_cheque_status_v1(uuid,text,text)');
  v_credit_account regprocedure := to_regprocedure('public.upsert_store_credit_account_v1(uuid,text,text,numeric,integer,boolean)');
  v_credit_repayment regprocedure := to_regprocedure('public.record_store_credit_repayment_v1(uuid,numeric,uuid,text)');
  v_balances regprocedure := to_regprocedure('public.get_store_credit_balances_v1(uuid)');
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'ورود فروشنده الزامی است';
  END IF;

  SELECT s.owner_id INTO v_owner
  FROM public.stores AS s
  WHERE s.id = p_store_id;

  IF NOT FOUND OR v_owner IS DISTINCT FROM v_user THEN
    RAISE EXCEPTION 'این فروشگاه متعلق به شما نیست';
  END IF;

  RETURN jsonb_build_object(
    'review_payment', coalesce((
      SELECT p.prosecdef AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
      FROM pg_proc AS p WHERE p.oid = v_review
    ), false),
    'cheque_status', coalesce((
      SELECT p.prosecdef AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
      FROM pg_proc AS p WHERE p.oid = v_cheque
    ), false),
    'credit_account', coalesce((
      SELECT p.prosecdef AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
      FROM pg_proc AS p WHERE p.oid = v_credit_account
    ), false),
    'credit_repayment', coalesce((
      SELECT p.prosecdef AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
      FROM pg_proc AS p WHERE p.oid = v_credit_repayment
    ), false),
    'balances', coalesce((
      SELECT p.prosecdef AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
      FROM pg_proc AS p WHERE p.oid = v_balances
    ), false)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.seller_get_finance_capabilities_v1(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.seller_get_finance_capabilities_v1(uuid) TO authenticated;

COMMIT;
