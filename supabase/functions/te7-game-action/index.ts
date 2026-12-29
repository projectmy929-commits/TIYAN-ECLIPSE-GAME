import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json",
};

const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: corsHeaders });

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return reply({ error: "POST required" }, 405);

  const authorization = req.headers.get("Authorization");
  if (!authorization?.startsWith("Bearer ")) return reply({ error: "Sign in required" }, 401);

  const url = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY") ?? Deno.env.get("SUPABASE_PUBLISHABLE_KEY");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !anonKey || !serviceKey) return reply({ error: "Server configuration unavailable" }, 500);

  try {
    const authClient = createClient(url, anonKey, {
      global: { headers: { Authorization: authorization } },
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { data: authData, error: authError } = await authClient.auth.getUser();
    const user = authData?.user;
    if (authError || !user) return reply({ error: "Invalid session" }, 401);

    const body = await req.json();
    const roomId = String(body?.room_id ?? "");
    const x = Number(body?.x), z = Number(body?.z);
    const sprint = body?.sprint === true;
    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(roomId) ||
        !Number.isFinite(x) || !Number.isFinite(z)) {
      return reply({ error: "Invalid movement payload" }, 400);
    }

    const admin = createClient(url, serviceKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { data: movement, error: moveError } = await admin.rpc("te7_apply_player_move", {
      p_room: roomId,
      p_user: user.id,
      p_x: x,
      p_z: z,
      p_sprint: sprint,
    });
    if (moveError) return reply({ error: "Movement rejected by server" }, 409);
    if (!movement?.ok) return reply(movement);

    const [{ data: room, error: roomError }, { data: game, error: gameError },
      { data: members, error: membersError }, { data: states, error: statesError }] = await Promise.all([
      admin.from("te7_rooms").select("status").eq("id", roomId).maybeSingle(),
      admin.from("te7_game_state").select("state").eq("room_id", roomId).maybeSingle(),
      admin.from("te7_room_members").select("user_id,player_role").eq("room_id", roomId),
      admin.from("te7_player_states").select("user_id,x,z").eq("room_id", roomId),
    ]);
    if (roomError || gameError || membersError || statesError) {
      return reply({ error: "Could not validate match outcome" }, 500);
    }
    if (!room || room.status !== "playing" || game?.state?.phase !== "playing") {
      return reply({ ...movement, finished: false });
    }

    const positions = new Map<string, { x: number; z: number }>(
      (states ?? []).map((s: any) => [s.user_id, { x: Number(s.x), z: Number(s.z) }] as const),
    );
    let captured = false;
    const runners = (members ?? []).filter((m: any) => m.player_role === "runner");
    const hunters = (members ?? []).filter((m: any) => m.player_role === "hunter");
    for (const runner of runners) {
      const rp = positions.get(runner.user_id);
      if (!rp) continue;
      for (const hunter of hunters) {
        const hp = positions.get(hunter.user_id);
        if (hp && Math.hypot(rp.x - hp.x, rp.z - hp.z) < 1.25) captured = true;
      }
    }

    const startedAt = Date.parse(game.state.started_at ?? "");
    const timedOut = Number.isFinite(startedAt) && Date.now() - startedAt >= 90000;
    let finished = false, result: string | null = null;
    if (captured || timedOut) {
      const { data: finishData, error: finishError } = await admin.rpc("te7_server_finish_round", {
        p_room: roomId,
        p_reason: captured ? "capture" : "timeout",
      });
      if (finishError) return reply({ error: "Server could not finalize the round" }, 500);
      finished = finishData?.finished === true;
      result = finishData?.result ?? null;
    }
    return reply({ ...movement, finished, result });
  } catch (error) {
    return reply({ error: error instanceof Error ? error.message : "Unexpected server error" }, 500);
  }
});
