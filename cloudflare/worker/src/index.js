import { DurableObject } from "cloudflare:workers";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const MAX_ROOM_PLAYERS = 8;
const WORLD_LIMIT = 46;
const WALK_SPEED = 4.5;
const SPRINT_SPEED = 8;
const CAPTURE_DISTANCE = 1.25;
const ROUND_MS = 90_000;
const MIN_PACKET_INTERVAL_MS = 60;

function json(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "content-type": "application/json; charset=utf-8",
      "cache-control": "no-store",
      "access-control-allow-origin": "*",
      "access-control-allow-headers": "authorization, content-type",
      "access-control-allow-methods": "GET, OPTIONS",
    },
  });
}

function parseBearerProtocol(header) {
  const protocols = String(header || "").split(",").map((x) => x.trim()).filter(Boolean);
  if (!protocols.includes("te7.v1")) return null;
  const authProtocol = protocols.find((x) => x.startsWith("bearer."));
  return authProtocol ? authProtocol.slice("bearer.".length) : null;
}

async function supabaseRequest(env, path, options = {}) {
  if (!env.SUPABASE_URL || !env.SUPABASE_PUBLISHABLE_KEY || !env.SUPABASE_SERVICE_ROLE_KEY) {
    throw new Error("Cloudflare Worker secrets are not configured");
  }
  const headers = new Headers(options.headers || {});
  headers.set("apikey", env.SUPABASE_SERVICE_ROLE_KEY);
  headers.set("authorization", `Bearer ${env.SUPABASE_SERVICE_ROLE_KEY}`);
  headers.set("accept", "application/json");
  return fetch(`${env.SUPABASE_URL.replace(/\/$/, "")}${path}`, {
    ...options,
    headers,
  });
}

async function verifyPlayerAndRoom(env, accessToken, roomId) {
  const authResponse = await fetch(
    `${env.SUPABASE_URL.replace(/\/$/, "")}/auth/v1/user`,
    {
      headers: {
        apikey: env.SUPABASE_PUBLISHABLE_KEY,
        authorization: `Bearer ${accessToken}`,
        accept: "application/json",
      },
    },
  );
  if (!authResponse.ok) return { error: "Invalid or expired Supabase session", status: 401 };
  const authUser = await authResponse.json();
  if (!authUser?.id) return { error: "Invalid Supabase identity", status: 401 };

  const roomQuery = new URLSearchParams({
    select: "id,status,mode,max_players",
    id: `eq.${roomId}`,
    limit: "1",
  });
  const membersQuery = new URLSearchParams({
    select: "user_id,player_role",
    room_id: `eq.${roomId}`,
  });
  const stateQuery = new URLSearchParams({
    select: "state",
    room_id: `eq.${roomId}`,
    limit: "1",
  });
  const blockQuery = new URLSearchParams({
    select: "blocker_id,blocked_id",
    or: `(blocker_id.eq.${authUser.id},blocked_id.eq.${authUser.id})`,
  });

  const [roomResponse, membersResponse, stateResponse, blocksResponse] = await Promise.all([
    supabaseRequest(env, `/rest/v1/te7_rooms?${roomQuery}`),
    supabaseRequest(env, `/rest/v1/te7_room_members?${membersQuery}`),
    supabaseRequest(env, `/rest/v1/te7_game_state?${stateQuery}`),
    supabaseRequest(env, `/rest/v1/te7_blocks?${blockQuery}`),
  ]);

  if (![roomResponse, membersResponse, stateResponse, blocksResponse].every((r) => r.ok)) {
    return { error: "Could not verify room membership with Supabase", status: 503 };
  }

  const [rooms, members, states, blocks] = await Promise.all([
    roomResponse.json(),
    membersResponse.json(),
    stateResponse.json(),
    blocksResponse.json(),
  ]);
  const room = rooms?.[0];
  const member = members?.find((m) => m.user_id === authUser.id);
  const gameState = states?.[0]?.state;

  if (!room || !member) return { error: "Room membership required", status: 403 };
  if (room.status !== "playing" || gameState?.phase !== "playing") {
    return { error: "The room is not in an active match", status: 409 };
  }
  if (!["runner", "hunter"].includes(member.player_role)) {
    return { error: "Invalid room role", status: 403 };
  }
  if (!Number.isInteger(room.max_players) || room.max_players < 2 ||
      room.max_players > MAX_ROOM_PLAYERS || members.length > room.max_players) {
    return { error: "Room capacity is invalid", status: 409 };
  }

  const otherIds = new Set(members.filter((m) => m.user_id !== authUser.id).map((m) => m.user_id));
  const blocked = (blocks || []).some((b) =>
    (b.blocker_id === authUser.id && otherIds.has(b.blocked_id)) ||
    (b.blocked_id === authUser.id && otherIds.has(b.blocker_id))
  );
  if (blocked) return { error: "Room unavailable because a player is blocked", status: 403 };

  const startedAt = Date.parse(gameState.started_at || "");
  if (!Number.isFinite(startedAt)) return { error: "Match start time is missing", status: 409 };

  return {
    userId: authUser.id,
    role: member.player_role,
    room,
    startedAt,
    members: members
      .map((m) => ({ user_id: m.user_id, player_role: m.player_role }))
      .sort((a, b) => a.user_id.localeCompare(b.user_id))
      .map((m, index, sorted) => {
        const rank = sorted.slice(0, index).filter((prior) => prior.player_role === m.player_role).length;
        const lane = rank % 4;
        const row = Math.floor(rank / 4);
        return {
          ...m,
          spawn_x: m.player_role === "runner" ? -5 + lane * 1.2 : 5 - lane * 1.2,
          spawn_z: m.player_role === "runner" ? 4 + row * 1.2 : -5 - row * 1.2,
        };
      }),
  };
}

export default {
  async fetch(request, env) {
    if (request.method === "OPTIONS") return json({ ok: true });
    const url = new URL(request.url);

    if (url.pathname === "/health") {
      return json({ service: "te7-room-transport", transport: "durable-object-websocket", ok: true });
    }

    const match = url.pathname.match(/^\/room\/([0-9a-f-]{36})$/i);
    if (!match || !UUID_RE.test(match[1])) return json({ error: "Not found" }, 404);
    if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") {
      return json({ error: "WebSocket upgrade required" }, 426);
    }

    const accessToken = parseBearerProtocol(request.headers.get("sec-websocket-protocol"));
    if (!accessToken || accessToken.length > 8192) {
      return json({ error: "Supabase access token missing" }, 401);
    }

    try {
      const authority = await verifyPlayerAndRoom(env, accessToken, match[1]);
      if (authority.error) return json({ error: authority.error }, authority.status);

      const id = env.ROOMS.idFromName(match[1]);
      const stub = env.ROOMS.get(id);
      const headers = new Headers(request.headers);
      headers.delete("authorization");
      headers.set("sec-websocket-protocol", "te7.v1");
      headers.set("x-te7-verified-user", authority.userId);
      headers.set("x-te7-verified-role", authority.role);
      headers.set("x-te7-room-id", match[1]);
      headers.set("x-te7-match-started-at", String(authority.startedAt));
      headers.set("x-te7-match-duration-ms", String(ROUND_MS));
      headers.set("x-te7-room-mode", authority.room.mode);
      headers.set("x-te7-room-members", JSON.stringify(authority.members));
      return stub.fetch(new Request(request, { headers }));
    } catch (error) {
      return json({
        error: error instanceof Error ? error.message : "Room transport unavailable",
      }, 503);
    }
  },
};

export class RoomObject extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
  }

  async fetch(request) {
    if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") {
      return json({ error: "WebSocket upgrade required" }, 426);
    }
    const userId = request.headers.get("x-te7-verified-user");
    const role = request.headers.get("x-te7-verified-role");
    const roomId = request.headers.get("x-te7-room-id");
    const startedAt = Number(request.headers.get("x-te7-match-started-at"));
    const durationMs = Number(request.headers.get("x-te7-match-duration-ms")) || ROUND_MS;
    if (!userId || !UUID_RE.test(roomId || "") || !["runner", "hunter"].includes(role) ||
        !Number.isFinite(startedAt)) {
      return json({ error: "Verified room identity missing" }, 401);
    }

    let members = [];
    try {
      members = JSON.parse(request.headers.get("x-te7-room-members") || "[]");
    } catch {
      return json({ error: "Invalid room member snapshot" }, 400);
    }
    if (!Array.isArray(members) || members.length < 2 || members.length > MAX_ROOM_PLAYERS) {
      return json({ error: "Invalid room member snapshot" }, 400);
    }
    const memberIds = new Set();
    for (const member of members) {
      if (!member || !UUID_RE.test(String(member.user_id || "")) ||
          !["runner", "hunter"].includes(member.player_role) || memberIds.has(member.user_id)) {
        return json({ error: "Invalid room member snapshot" }, 400);
      }
      memberIds.add(member.user_id);
    }
    if (!memberIds.has(userId) || members.find((member) => member.user_id === userId)?.player_role !== role) {
      return json({ error: "Verified player is not in the current room snapshot" }, 403);
    }

    const existing = this.ctx.getWebSockets().find((socket) =>
      socket.deserializeAttachment()?.userId === userId
    );
    let previousState = existing?.deserializeAttachment() || null;
    if (existing) {
      try { existing.close(4001, "Session replaced"); } catch {}
    }

    const stored = previousState ? null : await this.ctx.storage.get(`player:${userId}`);
    const canRestore = stored && Date.now() - Number(stored.savedAt || 0) < 120_000;
    const memberSpawn = members.find((member) => member.user_id === userId);
    const state = {
      userId,
      role,
      x: canRestore ? Number(stored.x) : previousState?.x ?? Number(memberSpawn.spawn_x),
      z: canRestore ? Number(stored.z) : previousState?.z ?? Number(memberSpawn.spawn_z),
      energy: canRestore ? Number(stored.energy) : previousState?.energy ?? 100,
      seq: previousState?.seq ?? 0,
      lastMoveAt: Date.now(),
      lastPacketAt: 0,
    };

    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    this.ctx.acceptWebSocket(server);
    server.serializeAttachment(state);

    const matchKey = "match";
    const meta = await this.ctx.storage.get(matchKey);
    if (!meta || meta.startedAt !== startedAt) {
      const nextMeta = {
        roomId,
        startedAt,
        durationMs,
        mode: request.headers.get("x-te7-room-mode") || "duo",
        finished: false,
        finishing: false,
        finishAttempts: 0,
      };
      await this.ctx.storage.put(matchKey, nextMeta);
      await this.ctx.storage.setAlarm(startedAt + durationMs);
    }

    const snapshot = this.onlinePlayers();
    server.send(JSON.stringify({ type: "snapshot", players: snapshot, serverTime: Date.now() }));
    this.broadcast({ type: "player_joined", player: this.publicState(state) }, server);

    return new Response(null, {
      status: 101,
      webSocket: client,
      headers: { "sec-websocket-protocol": "te7.v1" },
    });
  }

  onlinePlayers() {
    return this.ctx.getWebSockets().map((socket) => {
      const state = socket.deserializeAttachment();
      return state ? this.publicState(state) : null;
    }).filter(Boolean);
  }

  publicState(state) {
    return {
      user_id: state.userId,
      player_role: state.role,
      x: state.x,
      z: state.z,
      energy: state.energy,
      seq: state.seq,
      updated_at: new Date().toISOString(),
    };
  }

  broadcast(message, except = null) {
    const payload = JSON.stringify(message);
    for (const socket of this.ctx.getWebSockets()) {
      if (socket === except) continue;
      try { socket.send(payload); } catch {}
    }
  }

  async webSocketMessage(socket, message) {
    if (typeof message !== "string" || message.length > 2048) {
      try { socket.close(1008, "Invalid payload"); } catch {}
      return;
    }

    let packet;
    try { packet = JSON.parse(message); } catch {
      try { socket.close(1008, "Invalid JSON"); } catch {}
      return;
    }
    if (packet?.type !== "move") return;

    const state = socket.deserializeAttachment();
    if (!state?.userId || !Number.isInteger(packet.seq) ||
        !Number.isFinite(packet.x) || !Number.isFinite(packet.z) ||
        typeof packet.sprint !== "boolean") {
      this.sendCorrection(socket, state);
      return;
    }

    const now = Date.now();
    if (now - Number(state.lastPacketAt || 0) < MIN_PACKET_INTERVAL_MS) return;
    if (packet.seq <= Number(state.seq || 0)) return;
    if (Math.abs(packet.x) > WORLD_LIMIT + 1 || Math.abs(packet.z) > WORLD_LIMIT + 1) {
      this.sendCorrection(socket, state);
      return;
    }

    const elapsed = Math.max(0.05, Math.min(0.5, (now - Number(state.lastMoveAt || now)) / 1000));
    const sprint = packet.sprint && Number(state.energy) > 1;
    const speed = sprint ? SPRINT_SPEED : WALK_SPEED;
    const dx = packet.x - Number(state.x);
    const dz = packet.z - Number(state.z);
    const distance = Math.hypot(dx, dz);
    const maxDistance = speed * elapsed + 0.25;
    if (distance > maxDistance) {
      this.sendCorrection(socket, state);
      return;
    }

    state.x = Math.max(-WORLD_LIMIT, Math.min(WORLD_LIMIT, packet.x));
    state.z = Math.max(-WORLD_LIMIT, Math.min(WORLD_LIMIT, packet.z));
    state.energy = sprint
      ? Math.max(0, Number(state.energy) - 34 * elapsed)
      : Math.min(100, Number(state.energy) + 16 * elapsed);
    state.seq = packet.seq;
    state.lastMoveAt = now;
    state.lastPacketAt = now;
    socket.serializeAttachment(state);

    const update = { type: "state", player: this.publicState(state), serverTime: now };
    this.broadcast(update);
    await this.maybeFinishRound();
  }

  sendCorrection(socket, state) {
    if (!state) return;
    try {
      socket.send(JSON.stringify({ type: "state", player: this.publicState(state), correction: true }));
    } catch {}
  }

  async maybeFinishRound() {
    const meta = await this.ctx.storage.get("match");
    if (!meta || meta.finished) return;
    if (Date.now() - meta.startedAt >= meta.durationMs) {
      await this.finishRound("timeout");
      return;
    }

    const players = this.onlinePlayers();
    const runners = players.filter((p) => p.player_role === "runner");
    const hunters = players.filter((p) => p.player_role === "hunter");
    if (!runners.length || !hunters.length) return;

    const allRunnersCaught = runners.every((runner) =>
      hunters.some((hunter) => Math.hypot(runner.x - hunter.x, runner.z - hunter.z) < CAPTURE_DISTANCE)
    );
    if (allRunnersCaught) await this.finishRound("capture");
  }

  async finishRound(reason) {
    const meta = await this.ctx.storage.get("match");
    if (!meta || meta.finished || meta.finishing) return;
    if (!this.env.SUPABASE_URL || !this.env.SUPABASE_SERVICE_ROLE_KEY) {
      this.broadcast({ type: "error", message: "Server result service is not configured" });
      return;
    }

    meta.finishing = true;
    await this.ctx.storage.put("match", meta);
    try {
      const response = await fetch(
        `${this.env.SUPABASE_URL.replace(/\/$/, "")}/rest/v1/rpc/te7_server_finish_round`,
        {
          method: "POST",
          headers: {
            apikey: this.env.SUPABASE_SERVICE_ROLE_KEY,
            authorization: `Bearer ${this.env.SUPABASE_SERVICE_ROLE_KEY}`,
            "content-type": "application/json",
          },
          body: JSON.stringify({ p_room: meta.roomId, p_reason: reason }),
        },
      );
      if (!response.ok) throw new Error("Supabase result RPC returned " + response.status);

      const result = await response.json();
      meta.finished = true;
      meta.finishing = false;
      await this.ctx.storage.put("match", meta);
      await this.ctx.storage.deleteAlarm();
      this.broadcast({
        type: "round_finished",
        result: result?.result || "Round already finalized",
        reason,
      });
    } catch (error) {
      meta.finishing = false;
      meta.finishAttempts = Number(meta.finishAttempts || 0) + 1;
      await this.ctx.storage.put("match", meta);
      const retryDelay = meta.finishAttempts <= 3 ? 5_000 : 60_000;
      await this.ctx.storage.setAlarm(Date.now() + retryDelay);
      this.broadcast({ type: "error", message: "Match result save failed; server will retry." });
    }
  }

  async alarm() {
    const meta = await this.ctx.storage.get("match");
    if (!meta || meta.finished) return;
    if (Date.now() < meta.startedAt + meta.durationMs) {
      await this.ctx.storage.setAlarm(meta.startedAt + meta.durationMs);
      return;
    }
    await this.finishRound("timeout");
  }

  async webSocketClose(socket, code, reason) {
    const state = socket.deserializeAttachment();
    if (state?.userId) {
      await this.ctx.storage.put(`player:${state.userId}`, {
        x: state.x,
        z: state.z,
        energy: state.energy,
        role: state.role,
        savedAt: Date.now(),
      });
      this.broadcast({
        type: "player_disconnected",
        user_id: state.userId,
        code,
        reason: String(reason || "").slice(0, 80),
      }, socket);
    }
    try { socket.close(code, reason); } catch {}
  }

  async webSocketError(socket) {
    try { socket.close(1011, "WebSocket error"); } catch {}
  }
}
