-- Allow token-and-phone verified guest checkout to submit and inspect payment parts.
-- These SECURITY DEFINER functions independently validate tracking token + normalized customer phone.
GRANT EXECUTE ON FUNCTION public.create_guest_payment_parts_v2(uuid,text,uuid,jsonb) TO anon;
GRANT EXECUTE ON FUNCTION public.get_guest_payment_balance_v1(uuid,text) TO anon;
GRANT EXECUTE ON FUNCTION public.submit_guest_transfer_receipt_v1(uuid,text,uuid,uuid,text,text) TO anon;
