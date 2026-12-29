// DOKANTO: issue a short-lived private receipt download URL to the owning seller only.
const ALLOWED_ORIGINS = new Set([
  "https://dokanto.site.arianet.app",
  "https://dokanto-patch1-test.site.arianet.app",
  "https://hamidkhorsandi18-patch-1--dokanto.site.arianet.app",
]);
const PROJECT_URL = (Deno.env.get("ARIANET_BAAS_URL") ?? "").replace(/\/+$/, "");
const SERVICE_KEY = Deno.env.get("DOKANTO_SERVICE_ROLE_KEY") ?? Deno.env.get("DOKANTO_STORAGE_SECRET_KEY");
const BUCKET = "dokanto-receipts";

function corsHeaders(origin: string | null): Record<string,string> {
  return {
    ...(origin && ALLOWED_ORIGINS.has(origin) ? {"access-control-allow-origin":origin} : {}),
    "access-control-allow-methods":"POST, OPTIONS",
    "access-control-allow-headers":"authorization, apikey, content-type",
    "access-control-max-age":"86400",
    "vary":"Origin",
  };
}
function json(data:unknown,status=200,origin:string|null=null) {
  return new Response(JSON.stringify(data),{
    status,
    headers:{...corsHeaders(origin),"content-type":"application/json; charset=utf-8","cache-control":"no-store"},
  });
}
function isUuid(value:string):boolean {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
}
Deno.serve(async(req)=>{
  const origin=req.headers.get("origin");
  if(origin&&!ALLOWED_ORIGINS.has(origin))return json({error:"origin_not_allowed"},403,null);
  if(req.method==="OPTIONS"){
    if(!origin||!ALLOWED_ORIGINS.has(origin))return json({error:"origin_not_allowed"},403,null);
    return new Response(null,{status:204,headers:corsHeaders(origin)});
  }
  if(req.method!=="POST")return json({error:"method_not_allowed"},405,origin);
  if(!PROJECT_URL||!SERVICE_KEY)return json({error:"server_storage_not_configured"},503,origin);

  const authorization=req.headers.get("authorization")||"";
  const accessToken=authorization.replace(/^Bearer\s+/i,"").trim();
  if(!accessToken)return json({error:"seller_auth_required"},401,origin);

  let body:Record<string,unknown>;
  try{body=await req.json()}catch{return json({error:"invalid_json"},400,origin)}
  const receiptId=String(body.receipt_id??"").trim().toLowerCase();
  if(!isUuid(receiptId))return json({error:"invalid_receipt_id"},400,origin);

  const serviceHeaders={apikey:SERVICE_KEY,authorization:"Bearer "+SERVICE_KEY,accept:"application/json"};
  let user:{id:string};
  try{
    const response=await fetch(PROJECT_URL+"/auth/v1/user",{
      headers:{apikey:SERVICE_KEY,authorization:"Bearer "+accessToken,accept:"application/json"},
    });
    if(!response.ok)return json({error:"seller_auth_invalid"},401,origin);
    user=await response.json();
    if(!user?.id)return json({error:"seller_auth_invalid"},401,origin);
  }catch(error){
    console.error("Seller identity check failed",error);
    return json({error:"seller_auth_unavailable"},502,origin);
  }

  let receipts:Array<{id:string;order_id:string;payment_part_id:string;receipt_storage_path:string;status:string}>;
  try{
    const url=new URL(PROJECT_URL+"/rest/v1/order_payment_receipts");
    url.searchParams.set("select","id,order_id,payment_part_id,receipt_storage_path,status");
    url.searchParams.set("id","eq."+receiptId);
    url.searchParams.set("limit","1");
    const response=await fetch(url,{headers:serviceHeaders});
    if(!response.ok)return json({error:"receipt_lookup_failed"},502,origin);
    receipts=await response.json();
  }catch(error){
    console.error("Receipt lookup failed",error);
    return json({error:"receipt_lookup_failed"},502,origin);
  }
  const receipt=receipts[0];
  if(!receipt||!receipt.payment_part_id)return json({error:"receipt_not_found"},404,origin);

  const expectedPrefix="orders/"+receipt.order_id+"/payments/"+receipt.payment_part_id+"/";
  if(!receipt.receipt_storage_path.startsWith(expectedPrefix)||receipt.receipt_storage_path.includes("..")){
    return json({error:"receipt_path_invalid"},409,origin);
  }

  try{
    const orderUrl=new URL(PROJECT_URL+"/rest/v1/orders");
    orderUrl.searchParams.set("select","store_id");
    orderUrl.searchParams.set("id","eq."+receipt.order_id);
    orderUrl.searchParams.set("limit","1");
    const orderResponse=await fetch(orderUrl,{headers:serviceHeaders});
    if(!orderResponse.ok)return json({error:"order_lookup_failed"},502,origin);
    const orders=await orderResponse.json();
    const order=orders[0];
    if(!order)return json({error:"receipt_not_found"},404,origin);

    const storeUrl=new URL(PROJECT_URL+"/rest/v1/stores");
    storeUrl.searchParams.set("select","owner_id");
    storeUrl.searchParams.set("id","eq."+order.store_id);
    storeUrl.searchParams.set("limit","1");
    const storeResponse=await fetch(storeUrl,{headers:serviceHeaders});
    if(!storeResponse.ok)return json({error:"store_lookup_failed"},502,origin);
    const stores=await storeResponse.json();
    if(!stores[0]||stores[0].owner_id!==user.id)return json({error:"receipt_forbidden"},403,origin);

    const encodedPath=receipt.receipt_storage_path.split("/").map(encodeURIComponent).join("/");
    const signUrl=PROJECT_URL+"/storage/v1/object/sign/"+BUCKET+"/"+encodedPath;
    const signResponse=await fetch(signUrl,{
      method:"POST",
      headers:{...serviceHeaders,"content-type":"application/json"},
      body:JSON.stringify({expiresIn:600}),
    });
    const payload=await signResponse.json().catch(()=>({}));
    const rawUrl=payload.signedURL||payload.signedUrl||payload.url;
    if(!signResponse.ok||typeof rawUrl!=="string")return json({error:"receipt_signing_failed"},502,origin);
    let downloadUrl=new URL(rawUrl,PROJECT_URL);
    if(downloadUrl.pathname.startsWith("/object/sign/")){
      downloadUrl=new URL("/storage/v1"+downloadUrl.pathname+downloadUrl.search,PROJECT_URL);
    }
    if(downloadUrl.origin!==new URL(PROJECT_URL).origin||
       !downloadUrl.pathname.includes("/storage/v1/object/sign/"+BUCKET+"/")){
      return json({error:"receipt_signing_failed"},502,origin);
    }
    return json({download_url:downloadUrl.toString(),expires_in_seconds:600},200,origin);
  }catch(error){
    console.error("Private receipt signing failed",error);
    return json({error:"receipt_signing_failed"},502,origin);
  }
});
