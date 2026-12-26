// Guest-safe private receipt upload authorization for DOKANTO.
// The browser receives only a short-lived, single-object upload URL.
// The Service Key is read only inside this Edge Function and is never returned.
const PROJECT_URL = Deno.env.get("ARIANET_BAAS_URL");
const SERVICE_KEY = Deno.env.get("ARIANET_BAAS_SERVICE_ROLE_KEY");
const BUCKET = "dokanto-receipts";
const MAX_FILE_BYTES = 5 * 1024 * 1024;
const ALLOWED_TYPES = new Set(["image/jpeg", "image/png", "image/webp"]);

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
  });
}

function normalizePhone(value: string): string {
  const persian = "۰۱۲۳۴۵۶۷۸۹";
  const arabic = "٠١٢٣٤٥٦٧٨٩";
  let digits = value.trim().replace(/[۰-۹٠-٩]/g, (ch) => {
    const p = persian.indexOf(ch);
    if (p >= 0) return String(p);
    return String(arabic.indexOf(ch));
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
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  if (!PROJECT_URL || !SERVICE_KEY) {
    // Fail closed. Enable "Expose the Service Key" for Edge Functions in the
    // Arianet project settings before deploying; never put this key in the browser.
    return json({ error: "server_storage_not_configured" }, 503);
  }

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return json({ error: "invalid_json" }, 400);
  }

  const trackingToken = String(body.tracking_token ?? "").trim();
  const phone = String(body.phone ?? "");
  const contentType = String(body.content_type ?? "").toLowerCase().trim();
  const requestId = String(body.request_id ?? "").trim().toLowerCase();

  if (!isUuid(trackingToken) || !isUuid(requestId) || !phone.trim()) {
    return json({ error: "invalid_request" }, 400);
  }
  if (!ALLOWED_TYPES.has(contentType)) {
    return json({ error: "unsupported_file_type" }, 415);
  }

  const size = Number(body.file_size);
  if (!Number.isSafeInteger(size) || size < 1 || size > MAX_FILE_BYTES) {
    return json({ error: "file_size_out_of_range" }, 413);
  }

  const headers = {
    apikey: SERVICE_KEY,
    authorization: `Bearer ${SERVICE_KEY}`,
    accept: "application/json",
  };

  // Look up by the unguessable tracking token, then compare the phone on the
  // server. Do not disclose whether the token or phone was the mismatch.
  const orderUrl = new URL(`${PROJECT_URL}/rest/v1/orders`);
  orderUrl.searchParams.set("select", "id,customer_phone,order_status,final_amount");
  orderUrl.searchParams.set("tracking_token", `eq.${trackingToken}`);
  orderUrl.searchParams.set("limit", "1");

  let orders: Array<{ id: string; customer_phone: string; order_status: string; final_amount: string | number }>;
  try {
    const response = await fetch(orderUrl, { headers });
    if (!response.ok) {
      console.error("Order lookup failed", response.status);
      return json({ error: "order_verification_unavailable" }, 502);
    }
    orders = await response.json();
  } catch (error) {
    console.error("Order lookup network error", error);
    return json({ error: "order_verification_unavailable" }, 502);
  }

  const order = orders[0];
  if (!order || normalizePhone(order.customer_phone) !== normalizePhone(phone)) {
    return json({ error: "order_not_found" }, 404);
  }
  if (order.order_status === "cancelled") {
    return json({ error: "order_not_payable" }, 409);
  }
  const finalAmount = Number(order.final_amount);
  if (!Number.isFinite(finalAmount) || finalAmount <= 0 || !Number.isInteger(finalAmount)) {
    return json({ error: "order_amount_not_supported" }, 409);
  }

  const extension = contentType === "image/jpeg" ? "jpg" : contentType === "image/png" ? "png" : "webp";
  const objectPath = `orders/${order.id}/${requestId}.${extension}`;
  const encodedPath = objectPath.split("/").map(encodeURIComponent).join("/");
  const signUrl = `${PROJECT_URL}/storage/v1/object/upload/sign/${BUCKET}/${encodedPath}`;

  let signed: { url?: string; token?: string };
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
    signed = payload;
  } catch (error) {
    console.error("Private upload signing network error", error);
    return json({ error: "upload_authorization_failed" }, 502);
  }

  const uploadUrl = `${signUrl}?token=${encodeURIComponent(signed.token!)}`;
  return json({
    bucket: BUCKET,
    path: objectPath,
    upload_url: uploadUrl,
    method: "PUT",
    content_type: contentType,
    expires_in_seconds: 7200,
    max_file_bytes: MAX_FILE_BYTES,
    note: "The object remains private. Save this exact path with the payment part; do not create a public URL.",
  });
});
