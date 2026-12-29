// DOKANTO: authorize one private receipt upload for a verified transfer payment part.
// The Service Key is used only server-side and bypasses Storage RLS policies.
// The bucket itself remains private; the browser receives only a 2-hour upload URL.

const ALLOWED_ORIGINS = new Set([
  "https://dokanto.site.arianet.app",
  "https://dokanto-patch1-test.site.arianet.app",
  "https://hamidkhorsandi18-patch-1--dokanto.site.arianet.app",
]);
const PROJECT_URL = (Deno.env.get("ARIANET_BAAS_URL") ?? "").replace(/\/+$/, "");
const SERVICE_KEY = Deno.env.get("DOKANTO_SERVICE_ROLE_KEY") ?? Deno.env.get("DOKANTO_STORAGE_SECRET_KEY");
const BUCKET = "dokanto-receipts";
const MAX_FILE_BYTES = 5 * 1024 * 1024;
const ALLOWED_TYPES = new Set(["image/jpeg", "image/png", "image/webp"]);

function corsHeaders(origin: string | null): Record<string, string> {
  return {
    ...(origin && ALLOWED_ORIGINS.has(origin) ? { "access-control-allow-origin": origin } : {}),
    "access-control-allow-methods": "POST, OPTIONS",
    "access-control-allow-headers": "authorization, apikey, content-type",
    "access-control-max-age": "86400",
    "vary": "Origin",
  };
}

function json(data: unknown, status = 200, origin: string | null = null) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...corsHeaders(origin), "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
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
  if (origin && !ALLOWED_ORIGINS.has(origin)) return json({ error: "origin_not_allowed" }, 403, null);
  if (req.method === "OPTIONS") {
    if (!origin || !ALLOWED_ORIGINS.has(origin)) return json({ error: "origin_not_allowed" }, 403, null);
    return new Response(null, { status: 204, headers: corsHeaders(origin) });
  }
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405, origin);
  if (!PROJECT_URL || !SERVICE_KEY) return json({ error: "server_storage_not_configured" }, 503, origin);

  let body: Record<string, unknown>;
  try { body = await req.json(); }
  catch { return json({ error: "invalid_json" }, 400, origin); }

  const trackingToken = String(body.tracking_token ?? "").trim();
  const phone = String(body.phone ?? "");
  const paymentPartId = String(body.payment_part_id ?? "").trim().toLowerCase();
  const requestId = String(body.request_id ?? "").trim().toLowerCase();
  const contentType = String(body.content_type ?? "").toLowerCase().trim();
  const size = Number(body.file_size);

  if (!isUuid(trackingToken) || !isUuid(paymentPartId) || !isUuid(requestId) || !phone.trim()) {
    return json({ error: "invalid_request" }, 400, origin);
  }
  if (!ALLOWED_TYPES.has(contentType)) return json({ error: "unsupported_file_type" }, 415, origin);
  // This is an early UX check only. Storage enforces the actual 5 MiB bucket limit.
  if (!Number.isSafeInteger(size) || size < 1 || size > MAX_FILE_BYTES) {
    return json({ error: "file_size_out_of_range" }, 413, origin);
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
    if (!response.ok) return json({ error: "order_verification_unavailable" }, 502, origin);
    orders = await response.json();
  } catch (error) {
    console.error("Order lookup failed", error);
    return json({ error: "order_verification_unavailable" }, 502, origin);
  }

  const order = orders[0];
  if (!order || normalizePhone(order.customer_phone) !== normalizePhone(phone)) {
    return json({ error: "order_not_found" }, 404, origin);
  }
  if (order.order_status === "cancelled") return json({ error: "order_not_payable" }, 409, origin);
  const finalAmount = Number(order.final_amount);
  if (!Number.isFinite(finalAmount) || finalAmount <= 0 || !Number.isInteger(finalAmount)) {
    return json({ error: "order_amount_not_supported" }, 409, origin);
  }

  // The transfer part must belong to this exact order and store.
  const partUrl = new URL(`${PROJECT_URL}/rest/v1/order_payment_parts`);
  partUrl.searchParams.set("select", "id,order_id,store_id,method,status,amount");
  partUrl.searchParams.set("id", `eq.${paymentPartId}`);
  partUrl.searchParams.set("order_id", `eq.${order.id}`);
  partUrl.searchParams.set("store_id", `eq.${order.store_id}`);
  partUrl.searchParams.set("limit", "1");

  let parts: Array<{ id: string; order_id: string; store_id: string; method: string; status: string; amount: string | number }>;
  try {
    const response = await fetch(partUrl, { headers });
    if (!response.ok) return json({ error: "payment_part_verification_unavailable" }, 502, origin);
    parts = await response.json();
  } catch (error) {
    console.error("Payment part lookup failed", error);
    return json({ error: "payment_part_verification_unavailable" }, 502, origin);
  }

  const part = parts[0];
  if (!part || part.method !== "transfer" || !["pending", "submitted"].includes(part.status)) {
    return json({ error: "transfer_payment_part_not_found" }, 404, origin);
  }
  const partAmount = Number(part.amount);
  if (!Number.isSafeInteger(partAmount) || partAmount <= 0) {
    return json({ error: "payment_part_amount_invalid" }, 409, origin);
  }

  const extension = contentType === "image/jpeg" ? "jpg" : contentType === "image/png" ? "png" : "webp";
  const objectPath = `orders/${order.id}/payments/${part.id}/${requestId}.${extension}`;
  const encodedPath = objectPath.split("/").map(encodeURIComponent).join("/");
  const signEndpoint = `${PROJECT_URL}/storage/v1/object/upload/sign/${BUCKET}/${encodedPath}`;

  try {
    const response = await fetch(signEndpoint, {
      method: "POST",
      headers: { ...headers, "content-type": "application/json" },
      body: JSON.stringify({ upsert: true }),
    });
    const payload = await response.json().catch(() => ({}));

    // Arianet returns both url and token. Validate the returned URL and add its
    // token; do not assume the response is just { token }.
    if (!response.ok || typeof payload.url !== "string" || typeof payload.token !== "string" || !payload.token) {
      console.error("Private upload signing failed", response.status);
      return json({ error: "upload_authorization_failed" }, 502, origin);
    }

    // Storage may return either a full /storage/v1/... URL or a path
    // relative to the Storage API root (/object/...). Normalize both forms.
    const rawUploadUrl = String(payload.url).trim();
    let uploadUrl: URL;
    try {
      if (/^https?:\\/\\//i.test(rawUploadUrl)) {
        uploadUrl = new URL(rawUploadUrl);
      } else if (rawUploadUrl.startsWith("/storage/v1/")) {
        uploadUrl = new URL(rawUploadUrl, PROJECT_URL);
      } else if (rawUploadUrl.startsWith("/object/")) {
        uploadUrl = new URL(`/storage/v1${rawUploadUrl}`, PROJECT_URL);
      } else {
        uploadUrl = new URL(rawUploadUrl.replace(/^\\/+/, ""), `${PROJECT_URL}/storage/v1/`);
      }
    } catch {
      console.error("Storage returned an invalid upload URL");
      return json({ error: "upload_authorization_failed" }, 502, origin);
    }
    const expectedPath = new URL(signEndpoint).pathname;
    if (uploadUrl.origin !== new URL(PROJECT_URL).origin || uploadUrl.pathname !== expectedPath) {
      console.error("Storage returned an unexpected signed upload URL", uploadUrl.pathname);
      return json({ error: "upload_authorization_failed" }, 502, origin);
    }
    uploadUrl.searchParams.set("token", payload.token);

    return json({
      bucket: BUCKET,
      path: objectPath,
      upload_url: uploadUrl.toString(),
      method: "PUT",
      content_type: contentType,
      expires_in_seconds: 7200,
      max_file_bytes: MAX_FILE_BYTES,
      note: "Private object; persist this exact path against the transfer payment part. Never create a public URL.",
    }, 200, origin);
  } catch (error) {
    console.error("Private upload signing network error", error);
    return json({ error: "upload_authorization_failed" }, 502, origin);
  }
});
