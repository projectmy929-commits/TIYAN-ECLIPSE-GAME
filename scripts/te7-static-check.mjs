import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const root = process.cwd();
const htmlFiles = ["index.html", "runner-vs-hunter.html"];
const required = [
  "te7_send_friend_request", "te7_accept_friend_request", "te7_decline_friend_request",
  "te7_cancel_friend_request", "te7_remove_friend", "te7_block_player", "te7_unblock_player",
  "te7_report_player", "te7_send_room_invite", "te7_accept_room_invite",
  "te7_decline_room_invite", "te7_create_room", "te7_join_room", "te7_leave_room",
  "te7_reconnect_room", "te7_ensure_profile", "app_id:'tiyan-eclipse'", "__TE7_ROOM_WORKER_URL__", "connectGameSocket", "recoverConnection", "orientationchange", "padPointer"
];

function checkInlineScripts(file, html) {
  const scripts = [...html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)];
  assert.ok(scripts.length > 0, file + ": no script tags found");
  let checked = 0;
  for (let i = 0; i < scripts.length; i++) {
    const attrs = scripts[i][1], body = scripts[i][2];
    if (!body.trim()) continue;
    const isModule = /\btype\s*=\s*["']module["']/i.test(attrs);
    const tempFile = path.join(os.tmpdir(), "te7-" + process.pid + "-" + i + (isModule ? ".mjs" : ".cjs"));
    try {
      fs.writeFileSync(tempFile, body, "utf8");
      const result = spawnSync(process.execPath, ["--check", tempFile], { encoding: "utf8" });
      assert.equal(result.status, 0, file + " script " + (i + 1) + " failed syntax check:\n" + (result.stderr || result.stdout));
      checked++;
    } finally {
      try { fs.unlinkSync(tempFile); } catch {}
    }
  }
  assert.ok(checked > 0, file + ": no inline scripts checked");
  return checked;
}

for (const file of htmlFiles) {
  const html = fs.readFileSync(path.join(root, file), "utf8");
  const checked = checkInlineScripts(file, html);
  for (const marker of required) assert.ok(html.includes(marker), file + ": missing integration " + marker);
  assert.ok(!html.includes(".from('te7_friend_requests').insert"), file + ": direct friend request insert");
  assert.ok(html.includes("sb.rpc('te7_ensure_profile'"), file + ": app-scoped profile bootstrap missing");
  assert.ok(html.includes("new WebSocket(endpoint.toString()"), file + ": Cloudflare room WebSocket is missing");
  assert.ok(html.includes("bearer.'+session.access_token"), file + ": Supabase JWT missing from Worker handshake");
  assert.ok(html.includes("now-lastSend>=100"), file + ": movement rate is not limited to 10 Hz");
  assert.ok(html.includes("socketRoomId=currentRoom.id"), file + ": socket reconnect is not bound to its room");
  assert.ok(html.includes("gameSocketSeq=Math.max(gameSocketSeq,player.seq)"), file + ": reconnect sequence is not restored");
  assert.ok(html.includes("const ordered=[...members].sort"), file + ": deterministic player spawn ordering is missing");
  assert.ok(html.includes("ECLIPSE PASS — COMING SOON"), file + ": fair-play subscription concept missing");
  assert.ok(html.includes("Payments inactive"), file + ": subscription prototype must not imply live billing");
  assert.ok(!html.includes("te7-game-action"), file + ": legacy Edge Function movement call remains in the client");
  assert.ok(!html.includes("te7_player_states"), file + ": Supabase movement-state sync remains in the client");
  assert.ok(!html.includes("SUPABASE_SERVICE_ROLE_KEY"), file + ": service-role key marker in client");
  const ids = [...html.matchAll(/\bid=["']([^"']+)["']/g)].map((m) => m[1]);
  const duplicates = [...new Set(ids.filter((id, index) => ids.indexOf(id) !== index))];
  assert.deepEqual(duplicates, [], file + ": duplicate DOM IDs");
  console.log("PASS " + file + ": " + checked + " inline scripts, integration markers, unique IDs, no client service key");
}

// Cloudflare Worker and Pages build source syntax checks.
for (const file of ["cloudflare/worker/src/index.js", "scripts/build-cloudflare-pages.mjs"]) {
  const result = spawnSync(process.execPath, ["--check", path.join(root, file)], { encoding: "utf8" });
  assert.equal(result.status, 0, file + " failed syntax check:\n" + (result.stderr || result.stdout));
}
const worker = fs.readFileSync(path.join(root, "cloudflare/worker/src/index.js"), "utf8");
for (const marker of [
  "class RoomObject", "acceptWebSocket", "webSocketMessage", "webSocketClose",
  "idFromName", "/auth/v1/user", "te7_room_members", "te7_blocks",
  "te7_server_finish_round", "setAlarm", "MIN_PACKET_INTERVAL_MS",
  "memberSpawn.spawn_x", "memberSpawn.spawn_z", "spawn_x", "spawn_z",
  "Verified player is not in the current room snapshot", "speed * elapsed + 0.25"
]) assert.ok(worker.includes(marker), "Cloudflare Worker missing " + marker);
assert.ok(!worker.includes("te7-game-action"), "Worker still references the legacy movement Edge Function");
assert.ok(worker.includes('SUPABASE_URL.replace(/\\/$/, "")'), "Round-result endpoint must trim one trailing slash from SUPABASE_URL");
const wrangler = fs.readFileSync(path.join(root, "wrangler.toml"), "utf8");
assert.match(wrangler, /new_sqlite_classes\s*=\s*\["RoomObject"\]/, "SQLite Durable Object migration missing");
const deployWorkflow = fs.readFileSync(path.join(root, ".github/workflows/deploy-te7-cloudflare-preview.yml"), "utf8");
for (const marker of ["workflow_dispatch", "solo-preview", "online-preview", "SUPABASE_SERVICE_ROLE_KEY", "CLOUDFLARE_API_TOKEN", "te7-preview", "pages deploy"]) {
  assert.ok(deployWorkflow.includes(marker), "Preview deployment workflow missing " + marker);
}
assert.ok(!deployWorkflow.includes("supabase db push"), "Preview deployment must not apply production migrations");
assert.ok(!wrangler.includes("SUPABASE_SERVICE_ROLE_KEY ="), "Service-role key must not be a Wrangler plaintext var");

const migrations = [
  "supabase/migrations/20261230120000_te7_server_authoritative_actions.sql",
  "supabase/migrations/20261230143000_te7_social_room_lifecycle.sql",
  "supabase/migrations/20261230150000_te7_auth_profile_isolation.sql",
  "supabase/migrations/20261230170000_te7_room_block_race_guard.sql",
  "supabase/migrations/20261230180000_te7_durable_object_result_only.sql"
];
for (const file of migrations) {
  const sql = fs.readFileSync(path.join(root, file), "utf8");
  const publicRefs = [...sql.matchAll(/\bpublic\.([a-zA-Z_][a-zA-Z0-9_]*)/g)].map((m) => m[1]);
  const nonTe7 = [...new Set(publicRefs.filter((name) => !name.startsWith("te7_")))];
  assert.deepEqual(nonTe7, [], file + ": public references outside te7_ namespace");
  if (!file.includes("durable_object_result_only")) {
    assert.match(sql, /security\s+definer/i, file + ": expected SECURITY DEFINER routines");
    assert.match(sql, /search_path/i, file + ": pinned search_path declarations");
    const definerHeaders = [...sql.matchAll(/create or replace function[\s\S]*?security definer[\s\S]*?as \$function\$/gi)];
    for (const header of definerHeaders) {
      assert.match(header[0], /set search_path/i, file + ": SECURITY DEFINER routine without a pinned search_path");
    }
  }
  if (file.includes("auth_profile_isolation")) {
    assert.match(sql, /raw_user_meta_data\s*->>\s*'app_id'/i, file + ": auth app marker missing");
    assert.match(sql, /create or replace function public\.te7_ensure_profile/i, file + ": explicit profile bootstrap missing");
    assert.doesNotMatch(sql, /drop\s+trigger[\s\S]+auth\.users/i, file + ": shared Auth trigger must not be removed");
  }
  if (file.includes("durable_object_result_only")) {
    assert.match(sql, /revoke execute on function public\.te7_apply_player_move\(uuid, uuid, real, real, boolean\)[\s\S]*?from public, anon, authenticated, service_role/i, file + ": movement RPC still executable");
    assert.match(sql, /revoke execute on function public\.te7_finish_room\(uuid, text\)[\s\S]*?from public, anon, authenticated, service_role/i, file + ": legacy result RPC still executable");
    assert.match(sql, /grant execute on function public\.te7_server_finish_round\(uuid, text\)[\s\S]*?to service_role/i, file + ": server result RPC is not service-role-only");
  }
  if (file.includes("room_block_race_guard")) {
    assert.match(sql, /create or replace function public\.te7_accept_room_invite/i, file + ": invite acceptance replacement missing");
    assert.match(sql, /create or replace function public\.te7_join_room/i, file + ": room-code join replacement missing");
    assert.match(sql, /join public\.te7_blocks b/i, file + ": all-member block check missing");
    assert.match(sql, /pg_advisory_xact_lock[\s\S]*?hashtextextended/i, file + ": pair lock serialization missing");
    assert.match(sql, /v_member_ids[\s\S]*?is distinct from[\s\S]*?v_current_member_ids/i, file + ": room membership snapshot recheck missing");
    assert.match(sql, /revoke execute on function public\.te7_accept_room_invite\(uuid,text\) from public, anon/i, file + ": invite RPC public execution not revoked");
    assert.match(sql, /revoke execute on function public\.te7_join_room\(text,text\) from public, anon/i, file + ": join RPC public execution not revoked");
  }
  if (file.includes("social_room_lifecycle")) {
    const phase2Objects = [
      "public.te7_blocks", "public.te7_player_reports", "public.te7_match_history",
      "public.te7_match_participants", "public.te7_player_achievements",
      "public.te7_room_objectives", "public.te7_room_team_scores",
      "public.te7_seasons", "public.te7_player_activity", "public.te7_reconnect_room"
    ];
    for (const objectName of phase2Objects) {
      assert.ok(sql.includes(objectName), file + ": missing Phase 2 object " + objectName);
    }
    assert.match(sql, /cron\.schedule/i, file + ": scheduled room expiry job missing");
  }
  console.log("PASS " + file + ": TE7-only public references and security markers (structural check only; not SQL execution)");
}
