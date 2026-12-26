// DOKANTO: authorize one private receipt upload for a verified transfer payment part.
const ALLOWED_ORIGIN = "https://dokanto-preview.site.arianet.app";
const CORS_HEADERS = {
  "access-control-allow-origin": ALLOWED_ORIGIN,
  "access-control-allow-methods": "POST, OPTIONS",
  "access-control-allow-headers": "authorization, apikey, content-type",
  "access-control-max-age": "86400",
  "vary": "Origin",
};

const PROJECT_URL = Deno.env.get("ARIANET_BAAS_URL");
const SERVICE_KEY = Deno.env.get("DOKANTO_SERVICE_ROLE_KEY");
const BUCKET = "dokanto-receipts";
const MAX_FILE_BYTES = 5 * 1024 * 1024;
const ALLOWED_TYPES = new Set(["image/jpeg", "image/png", "image/webp"]);

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...CORS_HEADERS, "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
  });
}

function normalizePhone(value: string): string {
  const persian = "۰۱۲۳۴۵۶۷۸۹";
  const arabic = "٠١٢٣٤٥٦٧٨٩";
  let digits = value.trim().replace(/[۰-۹٠-٩]/g, (ch) => {
    const p = persian.indexOf(ch);
    return p >= 0 ? String(p) : String(arabic.indexOf(ch));
  }).replace(/\D/g, "");
  if (digits.startsWith("0098")) digits = "0" + digits.slice(4);
  else if (digits.startsWith("98") && digits.length === 12) digits = "0" + digits.slice(2);
  else if (digits.length === 10) digits = "0" + digits;
  return digits;
}

function isUuid(value: string): boolean {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
}

Deno.serve(async (req) => {
  const origin = req.headers.get("origin");
  if (req.method === "OPTIONS") {
    if (origin !== ALLOWED_ORIGIN) return json({ error: "origin_not_allowed" }, 403);
    return new Response(null, { status: 204, headers: CORS_HEADERS });
  }
  if (origin && origin !== ALLOWED_ORIGIN) return json({ error: "origin_not_allowed" }, 403);
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);
  if (!PROJECT_URL || !SERVICE_KEY) return json({ error: "server_storage_not_configured" }, 503);

  let body: Record<string, unknown>;
  try { body = await req.json(); }
  catch { return json({ error: "invalid_json" }, 400); }

  const trackingToken = String(body.tracking_token ?? "").trim();
  const phone = String(body.phone ?? "");
  const paymentPartId = String(body.payment_part_id ?? "").trim().toLowerCase();
  const requestId = String(body.request_id ?? "").trim().toLowerCase();
  const contentType = String(body.content_type ?? "").toLowerCase().trim();
  const size = Number(body.file_size);

  if (!isUuid(trackingToken) || !isUuid(paymentPartId) || !isUuid(requestId) || !phone.trim()) {
    return json({ error: "invalid_request" }, 400);
  }
  if (!ALLOWED_TYPES.has(contentType)) return json({ error: "unsupported_file_type" }, 415);
  if (!Number.isSafeInteger(size) || size < 1 || size > MAX_FILE_BYTES) {
    return json({ error: "file_size_out_of_range" }, 413);
  }

  const headers = {
    apikey: SERVICE_KEY,
    authorization: `Bearer ${SERVICE_KEY}`,
    accept: "application/json",
  };

  // Verify the order by its unguessable token and compare its phone server-side.
  const orderUrl = new URL(`${PROJECT_URL}/rest/v1/orders`);
  orderUrl.searchParams.set("select", "id,store_id,customer_phone,order_status,final_amount");
  orderUrl.searchParams.set("tracking_token", `eq.${trackingToken}`);
  orderUrl.searchParams.set("limit", "1");

  let orders: Array<{ id: string; store_id: string; customer_phone: string; order_status: string; final_amount: string | number }>;
  try {
    const response = await fetch(orderUrl, { headers });
    if (!response.ok) return json({ error: "order_verification_unavailable" }, 502);
    orders = await response.json();
  } catch (error) {
    console.error("Order lookup failed", error);
    return json({ error: "order_verification_unavailable" }, 502);
  }

  const order = orders[0];
  if (!order || normalizePhone(order.customer_phone) !== normalizePhone(phone)) {
    return json({ error: "order_not_found" }, 404);
  }
  if (order.order_status === "cancelled") return json({ error: "order_not_payable" }, 409);
  const finalAmount = Number(order.final_amount);
  if (!Number.isFinite(finalAmount) || finalAmount <= 0 || !Number.isInteger(finalAmount)) {
    return json({ error: "order_amount_not_supported" }, 409);
  }

  // A receipt is allowed only for a transfer component belonging to this order
  // and store. No arbitrary payment_part_id can be used.
  const partUrl = new URL(`${PROJECT_URL}/rest/v1/order_payment_parts`);
  partUrl.searchParams.set("select", "id,order_id,store_id,method,status,amount");
  partUrl.searchParams.set("id", `eq.${paymentPartId}`);
  partUrl.searchParams.set("order_id", `eq.${order.id}`);
  partUrl.searchParams.set("store_id", `eq.${order.store_id}`);
  partUrl.searchParams.set("limit", "1");

  let parts: Array<{ id: string; order_id: string; store_id: string; method: string; status: string; amount: string | number }>;
  try {
    const response = await fetch(partUrl, { headers });
    if (!response.ok) return json({ error: "payment_part_verification_unavailable" }, 502);
    parts = await response.json();
  } catch (error) {
    console.error("Payment part lookup failed", error);
    return json({ error: "payment_part_verification_unavailable" }, 502);
  }

  const part = parts[0];
  if (!part || part.method !== "transfer" || !["pending", "submitted"].includes(part.status)) {
    return json({ error: "transfer_payment_part_not_found" }, 404);
  }
  const partAmount = Number(part.amount);
  if (!Number.isSafeInteger(partAmount) || partAmount <= 0) {
    return json({ error: "payment_part_amount_invalid" }, 409);
  }

  const extension = contentType === "image/jpeg" ? "jpg" : contentType === "image/png" ? "png" : "webp";
  const objectPath = `orders/${order.id}/payments/${part.id}/${requestId}.${extension}`;
  const encodedPath = objectPath.split("/").map(encodeURIComponent).join("/");
  const signUrl = `${PROJECT_URL}/storage/v1/object/upload/sign/${BUCKET}/${encodedPath}`;

  try {
    const response = await fetch(signUrl, {
      method: "POST",
      headers: { ...headers, "content-type": "application/json" },
      body: JSON.stringify({}),
    });
    const payload = await response.json().catch(() => ({}));
    if (!response.ok || typeof payload.token !== "string" || !payload.token) {
      console.error("Private upload signing failed", response.status);
      return json({ error: "upload_authorization_failed" }, 502);
    }
    return json({
      bucket: BUCKET,
      path: objectPath,
      upload_url: `${signUrl}?token=${encodeURIComponent(payload.token)}`,
      method: "PUT",
      content_type: contentType,
      expires_in_seconds: 7200,
      max_file_bytes: MAX_FILE_BYTES,
      note: "Private object; persist this exact path against the transfer payment part. Never create a public URL.",
    });
  } catch (error) {
    console.error("Private upload signing network error", error);
    return json({ error: "upload_authorization_failed" }, 502);
  }
});
