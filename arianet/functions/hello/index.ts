// An example edge function: https://<project>.baas.arianet.app/functions/v1/hello
Deno.serve(async (req) => {
  const { name } = await req.json().catch(() => ({ name: "world" }));
  return new Response(JSON.stringify({ message: "Hello " + (name ?? "world") + "!" }), {
    headers: { "Content-Type": "application/json" },
  });
});
