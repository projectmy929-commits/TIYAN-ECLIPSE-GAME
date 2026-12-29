import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json",
};

const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: corsHeaders });

const clamp = (v: number, lo: number, hi: number) => Math.max(lo, Math.min(hi, v));

function segmentHitsObstacle(x0: number, z0: number, x1: number, z1: number) {
  const vx = x1 - x0, vz = z1 - z0, len2 = vx * vx + vz * vz;
  for (let i = 0; i < 22; i++) {
    const a = i * 2.4, r = 8 + (i % 5) * 3;
    const ox = Math.cos(a) * r, oz = Math.sin(a) * r;
    const t = len2 ? clamp(((ox - x0) * vx + (oz - z0) * vz) / len2, 0, 1) : 0;
    const dx = x0 + t * vx - ox, dz = z0 + t * vz - oz;
    if (Math.hypot(dx, dz) < 1.65) return true;
  }
  return false;
}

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
    const sprintRequested = body?.sprint === true;
    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(roomId) ||
        !Number.isFinite(x) || !Number.isFinite(z) || Math.abs(x) > 46 || Math.abs(z) > 46) {
      return reply({ error: "Invalid movement payload" }, 400);
    }

    const admin = createClient(url, serviceKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });

    const [{ data: room, error: roomError }, { data: member, error: memberError }, { data: game, error: gameError }] =
      await Promise.all([
        admin.from("te7_rooms").select("id,status").eq("id", roomId).maybeSingle(),
        admin.from("te7_room_members").select("player_role").eq("room_id", roomId).eq("user_id", user.id).maybeSingle(),
        admin.from("te7_game_state").select("state").eq("room_id", roomId).maybeSingle(),
      ]);
    if (roomError || memberError || gameError) return reply({ error: "Could not load match state" }, 500);
    if (!room || !member) return reply({ error: "Room membership required" }, 403);
    if (room.status !== "playing" || game?.state?.phase !== "playing") return reply({ error: "Match is not active" }, 409);

    const { data: previous, error: previousError } = await admin
      .from("te7_player_states")
      .select("x,z,energy,updated_at")
      .eq("room_id", roomId)
      .eq("user_id", user.id)
      .maybeSingle();
    if (previousError) return reply({ error: "Could not load player state" }, 500);

    const now = Date.now();
    const previousX = Number(previous?.x ?? 0), previousZ = Number(previous?.z ?? 0);
    const previousEnergy = Number(previous?.energy ?? 100);
    const elapsed = previous?.updated_at ? (now - Date.parse(previous.updated_at)) / 1000 : 0.16;
    if (previous && (!Number.isFinite(elapsed) || elapsed > 3)) {
      return reply({ ok: false, reason: "resync", x: previousX, z: previousZ, energy: previousEnergy });
    }
    const dt = clamp(elapsed, 0.08, 1.5);
    const sprint = sprintRequested && previousEnergy > 1;
    const speedLimit = sprint ? 8.8 : 5.1;
    const distance = Math.hypot(x - previousX, z - previousZ);
    if (distance > speedLimit * dt + 0.85 || segmentHitsObstacle(previousX, previousZ, x, z)) {
      return reply({ ok: false, reason: "movement_rejected", x: previousX, z: previousZ, energy: previousEnergy });
    }

    const energy = clamp(previousEnergy + (sprint ? -34 : 16) * dt, 0, 100);
    const { error: saveError } = await admin.from("te7_player_states").upsert({
      room_id: roomId,
      user_id: user.id,
      x,
      z,
      energy,
      player_role: member.player_role,
      updated_at: new Date(now).toISOString(),
    });
    if (saveError) return reply({ error: "Could not save validated movement" }, 500);

    const [{ data: members, error: membersError }, { data: states, error: statesError }] = await Promise.all([
      admin.from("te7_room_members").select("user_id,player_role").eq("room_id", roomId),
      admin.from("te7_player_states").select("user_id,x,z").eq("room_id", roomId),
    ]);
    if (membersError || statesError) return reply({ error: "Could not validate match outcome" }, 500);

    const positions = new Map<string, { x: number; z: number }>((states ?? []).map((s: any) => [s.user_id, { x: Number(s.x), z: Number(s.z) }] as const));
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
    const timedOut = Number.isFinite(startedAt) && now - startedAt >= 90000;
    let finished = false, result: string | null = null;
    if (captured || timedOut) {
      const reason = captured ? "capture" : "timeout";
      const { data: finishData, error: finishError } = await admin.rpc("te7_server_finish_round", {
        p_room: roomId,
        p_reason: reason,
      });
      if (finishError) return reply({ error: "Server could not finalize the round" }, 500);
      finished = finishData?.finished === true;
      result = finishData?.result ?? null;
    }

    return reply({ ok: true, x, z, energy, role: member.player_role, finished, result });
  } catch (error) {
    return reply({ error: error instanceof Error ? error.message : "Unexpected server error" }, 500);
  }
});
