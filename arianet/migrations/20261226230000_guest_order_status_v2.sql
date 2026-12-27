-- پیگیری سفارش نسخه ۲: افزودن روش تحویل به خروجی عمومی
-- این فایل فقط پیش‌نویس شاخه آزمایشی است؛ روی دیتابیس اجرا نشده است.

CREATE OR REPLACE FUNCTION public.get_guest_order_status_v2(
  p_tracking_token uuid
)
RETURNS TABLE(
  customer_name text,
  total_amount numeric,
  discount_amount numeric,
  final_amount numeric,
  payment_status text,
  order_status text,
  fulfillment_method text,
  created_at timestamptz
)
LANGUAGE sql
SECURITY DEFINER
SET search_path TO 'pg_catalog'
AS $function$
  SELECT
    o.customer_name,
    o.total_amount,
    o.discount_amount,
    o.final_amount,
    o.payment_status,
    o.order_status,
    o.fulfillment_method,
    o.created_at
  FROM public.orders AS o
  WHERE o.tracking_token = p_tracking_token
  LIMIT 1;
$function$;

REVOKE ALL ON FUNCTION public.get_guest_order_status_v2(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_guest_order_status_v2(uuid) TO anon, authenticated;
