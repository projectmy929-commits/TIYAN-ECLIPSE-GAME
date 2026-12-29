// TIYAN-ECLIPSE movement is served by the Cloudflare Durable Object room transport.
// This endpoint is intentionally retired. Do not restore client-to-Edge-Function
// position writes here; result finalization is handled by the room Durable Object.
const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json",
};

Deno.serve((req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  return new Response(JSON.stringify({
    error: "Movement transport has moved to the TIYAN-ECLIPSE room WebSocket.",
    code: "TE7_WEBSOCKET_REQUIRED",
  }), {
    status: 410,
    headers: corsHeaders,
  });
});
