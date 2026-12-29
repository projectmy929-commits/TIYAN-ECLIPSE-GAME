# TIYAN-ECLIPSE 7 — Multiplayer Security & Phase 2 Audit

Audit date: 2026-12-30  
Target Supabase project: Mechanical-PAHU-Hub  
Working branch: `te7/multiplayer-audit-hardening`  
Pull request: Draft PR #3  
Scope: TE7-only implementation and read-only production inspection. No PAHU tables, policies, records, or Edge Functions were changed.

> **Release status:** Phase 2 code is prepared on the feature branch. It is **not production-deployed, not database-validated, and not yet verified on Android devices or with multiple accounts**. Keep PR #3 in draft.

## 1. Existing TE7 backend inventory

The live project was inspected read-only. Existing TE7 tables at audit time:

- `te7_profiles` — permanent 12-digit player UID and display name
- `te7_friend_requests`, `te7_friendships`
- `te7_rooms`, `te7_room_members`, `te7_room_invites`
- `te7_game_state`, `te7_player_states`

All eight existing tables had RLS enabled. Their row counts were zero during the audit, and the Supabase Auth user count was zero. The UID sequence was configured for 12-digit values. The existing Auth insert trigger currently creates a TE7 profile for every new account in the shared Supabase Auth instance. That is a cross-app side effect. The new branch migration `20261230150000_te7_auth_profile_isolation.sql` restricts automatic profile creation to signups tagged `app_id='tiyan-eclipse'` and adds `te7_ensure_profile()` for a person who explicitly signs into TIYAN-ECLIPSE with an existing Auth account. Until that migration is applied, the live trigger remains unscoped. Existing room constraints support duo (2 players) and squad (up to 8 players). Relevant TE7 tables were included in Realtime publication.

The TE7 tables currently share the Supabase `public` schema with PAHU tables and use a `te7_` namespace. This is logical namespace separation, not a physically separate PostgreSQL schema or project; do not describe it as hard database-level isolation.

The production migration history contains the TE7 core migrations through `20261229190117_te7_online_round_finish_and_role_swap`. The following feature-branch migrations are not present in production migration history:

- `20261230120000_te7_server_authoritative_actions.sql`
- `20261230143000_te7_social_room_lifecycle.sql`
- `20261230150000_te7_auth_profile_isolation.sql`

No SQL migration or production table change was applied during this phase. The Auth profile-isolation migration is source-only until it is validated in a disposable database and deployed with approval.

## 2. Phase 2 implementation on the feature branch

### 2.1 Social system

Both `index.html` and `runner-vs-hunter.html` now contain UI wiring for:

- 12-digit UID search and server-validated friend request submission
- Incoming accept/decline and outgoing cancellation
- Friend list with online/offline presence
- Friend removal
- Block/unblock, including a blocked-player list
- Player reporting with the five requested categories and optional details
- Room invite accept/decline
- Display-name editing
- Inline success/error status messages and confirmation prompts

The UI uses the new `te7_send_friend_request` RPC instead of directly inserting into `te7_friend_requests`.

The Phase 2 migration adds or replaces TE7 RPCs for request send/cancel/accept/decline, friend removal, block/unblock, reporting, and invite send/accept/decline. The intended server-side limits are 20 outgoing friend requests per hour and 5 reports per 10 minutes per reporter; report details are limited to 500 characters. Pair-level advisory locks and partial unique indexes are intended to make duplicate requests/invites deterministic.

### 2.2 Room lifecycle and reconnection

The Phase 2 migration adds:

- `te7_rooms.expires_at` with a 30-minute waiting-room lifetime
- A five-minute `pg_cron` cleanup job named `te7-expire-waiting-rooms`

At the read-only production check, `pg_cron` 1.6.4 and `cron.job` were present, but there was no TE7 job yet because the migration has not been applied. The migration explicitly fails rather than silently skipping scheduling when `cron.job` is unavailable.
- Server-validated room join/invite acceptance with status, expiry, capacity and block checks
- Per-player membership locks to serialize room creation/join/leave/invite acceptance and prevent a player from joining multiple active rooms through the new RPC paths
- Idempotent same-room joins and pending invite handling
- Safe leave behavior, host transfer to the earliest remaining member, and empty-room closure
- Active-match leave handling: if a team becomes empty, the round is ended and the lobby is returned to a waiting state; otherwise the match is allowed to continue
- `te7_reconnect_room()` so a signed-in player can restore their latest active room after reload

The client now shows room status, player count, host, ready state and waiting-room expiry. It includes a leave-room action and calls the reconnect RPC after sign-in.

**Disconnect boundary:** network loss intentionally does not immediately delete membership, so a player can reconnect. There is not yet a server heartbeat/grace-period policy that automatically marks a stale player as left. An explicit leave is handled by the lifecycle RPC; a hard disconnect can leave a temporary inactive member in the room until reconnect, match completion, or manual leave.

### 2.3 Security hardening

The Phase 2 SQL source contains:

- RLS-enabled `te7_blocks` and `te7_player_reports`
- Direct client DML revocations for social writes and authoritative room/game/player state; mutations are routed through narrow SECURITY DEFINER RPCs
- Pinned search paths for TE7 SECURITY DEFINER functions
- Explicit PUBLIC/anon execution revocations and authenticated/service-role grants according to function purpose
- Block checks in friend-request creation/acceptance and room-invite send/accept
- Input validation, self-action rejection, rate limits and row/pair locks
- A qualified outer-table reference in the room-objective read policy

The Phase 1 movement migration was also adjusted so a client returning from a long background pause does not remain movement-locked, while elapsed movement time is clamped to avoid granting a large position jump. The legacy client-supplied `te7_finish_room` result RPC is revoked rather than being exposed to the service role.

**Important:** these are source-level protections until the migrations are run in an isolated database and reviewed against the resulting catalog. Live production grants/policies remain at their pre-Phase-2 state because migrations were deliberately not applied.

## 3. Expandable gameplay data model

The Phase 2 migration prepares the following TE7-only tables:

| Table | Purpose | Current status |
|---|---|---|
| `te7_match_history` | Match outcome and summary | Schema only |
| `te7_match_participants` | Per-player role and stats | Schema only |
| `te7_player_achievements` | Achievement progress/unlocks | Schema only |
| `te7_room_objectives` | Squad/team objective progress | Schema only |
| `te7_room_team_scores` | Per-team score and round statistics | Schema only |
| `te7_seasons` | Seasonal event configuration | Schema only |
| `te7_player_activity` | Friend-visible activity feed records | Schema only |

RLS and scoped read policies are defined for these tables. No gameplay write APIs, scoring loop, activity publisher, achievements engine, season scheduler, or admin moderation dashboard has been implemented. These features must be presented as **future architecture**, not working multiplayer features. Profile editing currently covers display name only; avatar upload/customization is not implemented.

## 4. Android/gameplay reliability changes

Both HTML game entry points were updated in parallel:

- Realtime channel teardown before replacing subscriptions
- Re-subscribe logic after browser network recovery and when the app returns to foreground
- Room and global-presence resubscription without intentionally accumulating duplicate channel instances
- Auth-loss cleanup for room and presence channels
- Pointer capture with a tracked joystick pointer and pointer-cancel release
- Resize and orientation-change renderer updates
- Movement input cleared when the document is backgrounded
- Room leave/return-to-lobby handling
- Matching social/room UI markers in both game entry files

The game remains HTML/Three.js rather than a native Android APK. These changes have not yet been exercised on a physical Android device, Android WebView, or different aspect ratios. Solo mode was not runtime-tested in this phase.

## 5. Files changed on the feature branch

- `.github/workflows/te7-static-check.yml` — branch/PR static-check workflow
- `scripts/te7-static-check.mjs` — inline JavaScript syntax and integration-marker checks
- `docs/TE7-MULTIPLAYER-AUDIT.md` — this audit and Phase 2 report
- `index.html` — social, room and Android browser lifecycle wiring
- `runner-vs-hunter.html` — matching social, room and Android browser lifecycle wiring
- `supabase/functions/te7-game-action/index.ts` — Phase 1 JWT-protected server action already on this branch
- `supabase/migrations/20261230120000_te7_server_authoritative_actions.sql`
- `supabase/migrations/20261230143000_te7_social_room_lifecycle.sql`
- `supabase/migrations/20261230150000_te7_auth_profile_isolation.sql`

All new public database references in the three migrations use the `te7_` namespace. The migrations remain files on the feature branch only.

## 6. Test evidence

### Static checks performed in this work session

| Check | Result |
|---|---|
| JavaScript parser compile of inline scripts in `index.html` | PASS — 4 scripts |
| JavaScript parser compile of inline scripts in `runner-vs-hunter.html` | PASS — 3 scripts |
| Duplicate HTML IDs | PASS — none found |
| Required social/room/reconnect markers in both HTML files | PASS |
| Direct client insert into `te7_friend_requests` | PASS — not present |
| Service-role key marker in client HTML | PASS — not present |
| Public SQL references outside `te7_` namespace | PASS — none found by structural scan |
| GitHub Actions static workflow | PASS — run #26 (`52596625193`), completed successfully on the feature branch; inline JS syntax/integration checks all passed |

These are parser/structural checks. The green CI run executes the Node static-check script, not browser gameplay. They are not PostgreSQL migration execution, RLS integration, multiplayer simulation, or device tests.

### Backend and device tests not executed

No isolated Supabase database was available for applying and rolling back the migrations. No test accounts were created, and production migrations were not applied. Therefore the following remain **NOT TESTED**:

- Friend request send/accept/decline/cancel across two accounts
- Friend removal, block/unblock and report persistence/rate limits
- Room creation, code join, invitation send/accept/decline
- Duo full-room rejection and 8-player squad capacity
- Concurrent duplicate joins/invites and competing room actions
- Host transfer, empty-room closure and active-match leave behavior
- Waiting-room expiration and actual scheduled cron execution
- Reconnect after reload, network loss and Android background/foreground
- Unauthorized RPC calls and real RLS behavior after migrations
- End-to-end Edge Function movement and server-derived round outcome
- Two-device 1v1, multi-account squad, Android touch/orientation and solo regression

## 7. Known limitations and release blockers

1. **Production migration not applied.** Branch frontend depends on the new RPCs and `expires_at`; deploying HTML without the matching database migration will cause missing-RPC/column failures. Deploy frontend and migrations as one controlled release.
2. **No isolated SQL validation.** Function syntax, migration ordering, catalog grants, policies and cron creation still need a disposable test database. The Auth profile-isolation migration is also source-only.
3. **No real accounts/devices.** Production currently had zero Auth users during inspection; no end-to-end or two-device evidence exists.
4. **Disconnect grace policy missing.** A hard network loss keeps room membership for reconnect; no heartbeat expiry or automatic stale-member removal is implemented.
5. **Moderation is basic.** Block/report submissions exist in the branch design; a moderator queue, investigation workflow and admin review UI are not implemented.
6. **Future gameplay tables are not active features.** Objectives, score/statistics history, achievements, friend activity and seasons have schemas only.
7. **Avatar customization is not implemented.** The current profile UI edits display name only.
8. **Server obstacle validation needs map alignment.** The movement RPC uses a server-side obstacle model that has not yet been validated against the shipped scene geometry.

## 8. Controlled release checklist

Before changing PR #3 from draft or applying any production migration:

1. Apply both migrations in order to an isolated Supabase database and run SQL/catalog/RLS/security tests.
2. Verify all SECURITY DEFINER owners, search paths, grants, policies and the cron job in the resulting database.
3. Test friend and room flows with two or more synthetic accounts, including concurrent requests and block races.
4. Test duo and full 8-player squad capacity, host transfer, empty-room closure, match leave and room expiry.
5. Test Android physical devices and WebView: joystick, dash, jump, orientation, background/foreground, network interruption and recovery.
6. Confirm solo regression and server-authoritative movement against the actual map geometry.
7. Deploy matching frontend and migrations together only after a separate release approval.

## 9. Project protection record

- No change was made to `main`.
- No PR merge or production release was performed.
- No production migration was applied.
- No PAHU table, record, policy or existing PAHU Edge Function was changed.
- The service-role key remains server-side in the existing Edge Function environment; it is not present in either game HTML file.
- Draft PR #3 remains the review boundary for this feature branch.

## 9. Phase 2 follow-up — free-stack review and room-block race fix (2026-12-30)

### Repository state correction

PR #3 was already merged into `main` before this follow-up session, and its original head branch had been deleted. To honor the instruction not to edit `main`, the working branch `te7/multiplayer-audit-hardening` was recreated from the merged `main` state. All follow-up changes in this section are on that feature branch only. No new merge or release was performed.

### New security finding and source fix

The original `te7_accept_room_invite` checked whether the invite recipient was blocked by the invite sender, but it did not check whether the recipient had blocked (or was blocked by) another current room member. The room-code join RPC already checked all current members. That mismatch could let an invite bypass the room-wide block rule.

New migration:
- `supabase/migrations/20261230170000_te7_room_block_race_guard.sql`

It replaces only the TE7 invite-accept and room-code-join RPCs. Both functions now:
- Acquire the recipient's room-membership lock.
- Acquire canonical pair locks against the current room members (and invite sender).
- Lock the room row only after pair locks, avoiding the pair-lock/room-lock inversion.
- Re-check the room membership snapshot after the room row is locked; if it changed, the action fails safely and asks the player to retry.
- Reject entry if any current room member has a block relationship with the joining player.
- Preserve room expiry, capacity, duplicate-join, current-room and inviter-membership checks.
- Explicitly revoke public/anon execution and grant the RPCs to authenticated users.

The change is a source-level fix only. The migration has not been applied to Supabase production and has not been executed in a disposable PostgreSQL database.

### Free-only platform review

- Keep the existing Supabase Free project for Auth, player profiles, friends and room setup while usage stays within its free quotas.
- Use Cloudflare Pages Free for static HTML/Three.js hosting; the documented limits include 20,000 files per site and 25 MiB per file.
- Do not use the current per-160ms Edge Function movement loop as a long-term free-tier architecture. It invokes the Edge Function roughly 6.25 times per active player per second, which can exceed free invocation quotas quickly. Realtime message quotas also make constant per-frame database broadcasts unsuitable for sustained free use.
- A peer-to-peer WebRTC data channel is a possible future movement transport that reduces server movement traffic, but it requires signaling and STUN/TURN connectivity; direct peer connections are not guaranteed on every network. It is not implemented or tested in this phase.

### Additional checks

- The static checker now includes the new migration and asserts the all-member block check, canonical pair-lock serialization, membership snapshot re-check, and RPC execute grants.
- Both game entry pages still expose matching social and room function names and the same backend integration markers.
- No SQL execution, two-account test, Android/WebView test, or network reconnection test was performed in this follow-up.

### CI follow-up correction

The first GitHub Actions runs for this follow-up (run #47 and run #48) failed in the newly added static-check assertions because the regex literals were over-escaped. The HTML syntax/integration checks and the first three migration structural checks had passed before that assertion failure. The regex source was corrected in subsequent branch commits. A direct source-level evaluation of all seven new migration assertions now returns true, but no new GitHub Actions run has been recorded for the corrected head commit yet. Therefore the latest CI status is **not verified green**.

## 10. Cloudflare Durable Object movement transport (2026-12-30)

### Source implementation on the feature branch

The game movement path has been changed from Supabase Edge Function calls / Supabase player-state rows to a Cloudflare room WebSocket:

- `cloudflare/worker/src/index.js` exposes `/room/{room UUID}` and maps each room UUID to one `RoomObject` using `ROOMS.idFromName(roomId)`.
- `wrangler.toml` configures a SQLite-backed Durable Object class. SQLite is the Durable Objects storage backend available on Cloudflare Workers Free.
- The Worker validates the caller's Supabase access token through `/auth/v1/user`, then checks the room status, membership, role, match state, capacity and current block relationships using the Supabase Data API. It removes the browser bearer token before forwarding the WebSocket request to the Durable Object.
- The Durable Object uses the Hibernation WebSocket API. Per-socket attachments hold live position, energy, role and sequence state; the last position is persisted on disconnect for a two-minute reconnect restore window.
- The clients send only changed positions, with a 100 ms minimum interval (maximum 10 updates/second per active moving player). Supabase Realtime player-position subscriptions and the `te7-game-action` Edge Function call have been removed from both HTML game clients. Supabase Realtime remains only for low-frequency room/lobby/match-state changes and global presence.
- The server checks map bounds, packet sequence, per-socket update rate, movement distance, sprint state and stamina. This is a basic anti-teleport layer, not a complete anti-cheat or obstacle-collision simulation.
- A Durable Object alarm handles the match timeout even when no player is moving. Capture is checked against live connected Runner/Hunter positions.
- The Durable Object calls `te7_server_finish_round` using the server-only Supabase service-role secret. The browser never receives that secret.
- `supabase/functions/te7-game-action/index.ts` is now a retired 410 stub in branch source. Existing deployed Edge Function code is not changed until a separately approved deployment.
- `scripts/build-cloudflare-pages.mjs` copies only `index.html` and `runner-vs-hunter.html` to `dist/` and injects the public `TE7_ROOM_WORKER_URL` Pages build variable. The game refuses to start online until a Worker URL is configured, avoiding a fake online session.
- `20261230180000_te7_durable_object_result_only.sql` revokes the old movement RPC and client result RPC and keeps `te7_server_finish_round` service-role-only. It is not applied to production.

### Free-tier pricing and quota verification

Official provider documentation was checked on 2026-12-30:

- Cloudflare Durable Objects Free includes 100,000 requests/day. A WebSocket connection counts as a request; incoming WebSocket messages are counted at a 20:1 ratio for billing; outgoing WebSocket messages and protocol pings are free. SQLite DOs are required for Free. Hibernation avoids billable duration while the object is idle and eligible to hibernate. References: https://developers.cloudflare.com/durable-objects/platform/pricing/ and https://developers.cloudflare.com/durable-objects/best-practices/websockets/
- Supabase Realtime Free currently lists 200 concurrent connections and 100 messages/second. Broadcast counts one sent message plus one message per subscribed recipient. The Free monthly message quota is 2 million. References: https://supabase.com/docs/guides/realtime/limits, https://supabase.com/docs/guides/platform/manage-your-usage/realtime-messages and https://supabase.com/docs/guides/realtime/pricing

Free-tier capacity warning (assuming every connected player is continuously moving at the 10 Hz maximum, not merely connected):

| Room load | Incoming WS messages | DO request-equivalent/day |
|---|---:|---:|
| 1v1, 2 players | 20/sec | ~86,400 |
| Squad, 8 players | 80/sec | ~345,600 |

The calculation is incoming messages ÷ 20 × 86,400 seconds. Initial WebSocket upgrades, alarms, other rooms and other Worker traffic add usage; all room objects share the account's daily allowance. Thus the 1v1 upper-bound example is close to the 100,000/day limit, and an always-moving 8-player squad at 10 Hz exceeds it. The earlier estimate of roughly 54,000/day applies to 12.5 incoming messages/second, not 20 messages/second. Do not promise unlimited free 8-player sessions.

### Required deployment sequence and blockers

1. Configure Cloudflare Worker secret `SUPABASE_SERVICE_ROLE_KEY` using Wrangler's secret prompt. Never put it in source, `wrangler.toml` vars, Pages build variables, HTML or browser storage.
2. Deploy the Worker and confirm its `/health` response.
3. Configure Cloudflare Pages from the repository with build command `node scripts/build-cloudflare-pages.mjs`, output `dist`, and build variable `TE7_ROOM_WORKER_URL` set to the public Worker origin. Rebuild the pages.
4. Validate migrations `20261230120000`, `20261230143000`, `20261230150000`, `20261230170000`, then `20261230180000` in a disposable database, in that order. The new result-only migration depends on the earlier server-result RPC.
5. Test two separate accounts on two Android devices, then test squad behavior, disconnect/reconnect, timeout, capture, and usage accounting.
6. Only after those gates, separately approve and deploy production migrations / frontend. No Cloudflare deployment, Supabase migration or live Edge Function update was performed in this work session.

### Remaining technical limitations

- The Worker does not yet reproduce the full scene obstacle geometry server-side; speed and world bounds are checked, but obstacle bypass remains a known gameplay-validation gap.
- Capture currently considers connected sockets. A disconnected player restores their last saved position when they reconnect, but disconnected-player grace rules and stale-member cleanup remain a separate lifecycle task.
- No Worker runtime test, Durable Object local simulation, SQL execution, two-account room test, Android WebView test or real network-loss test was performed. GitHub static CI cannot prove a Cloudflare WebSocket connection or match finalization works end to end.

### Latest automated evidence — run #78 / #79

- GitHub Actions run #78 (push) and run #79 (pull request) both completed successfully on the current PR head.
- The checks parsed both HTML inline scripts, verified social/Auth/room integration markers, checked the Worker and Pages builder JavaScript syntax, checked the SQLite Durable Object binding and no plaintext service-role var, and structurally inspected the five TE7 migration sources.
- Results are source/static validation only. They do not execute Cloudflare Durable Objects, authenticate a real Supabase user through the Worker, execute PostgreSQL migrations, or test separate Android devices.

## 11. Follow-up hardening and Eclipse Pass concept (2026-12-30)

- Durable Object now rejects malformed or duplicate member snapshots, requires 2–8 valid player UUIDs with valid roles, and confirms the connecting player is present with the same role as the verified Supabase membership.
- Movement distance tolerance was reduced from 0.65 to 0.25 world units per accepted packet. This tightens the basic speed check but may require tuning against real Android network jitter; no device latency test has been performed.
- Both game lobby HTML files now show an **Eclipse Pass — Coming Soon** concept. The core game and all modes remain free in the proposal. The pass is cosmetic-only (outfits, skins, profile frames and seasonal rewards), with no movement, damage or competitive advantage. The UI explicitly says payments are inactive. No billing SDK, payment gateway, subscription table, charge or paid access gate has been added.
- Static CI assertions now check the subscription prototype is clearly non-operational and that the stricter room snapshot / movement checks remain present.

### Latest follow-up CI — run #88

GitHub Actions pull-request run #88 completed successfully on the follow-up code commit. It includes the updated HTML integration assertions, subscription-prototype non-payment assertions, Worker source syntax and security-marker checks, and structural migration checks. Push run #87 was still in progress at the last status check. These remain static checks only.

## 11. Production database readiness check (2026-12-30)

A fresh read-only catalog query against the current `Mechanical-PAHU-Hub` production project found only these TE7 public RPCs: friend accept/decline, room create/join/start, room invite send/accept, profile signup trigger, and legacy `te7_finish_room`. It did not find `te7_ensure_profile`, the current Phase 2 friend/block/report/leave/reconnect RPC set, `te7_apply_player_move`, or `te7_server_finish_round`. The Supabase migration history also has no entries for the Phase 1/2 migration files dated 2026-12-30.

This means:
- The guest solo mode in the HTML does not need Supabase and can be used once the static game page is hosted.
- Signed-in social/lobby functions will fail against the current production schema until the missing TE7 migrations are applied.
- The Cloudflare Worker can validate active room membership only when the room schema is populated, but it cannot finalize a match in production until `te7_server_finish_round` exists.
- The migration set must be validated in a disposable PostgreSQL database and explicitly approved before production application. No production migration was run in this session.

### Manual preview deployment

Added `.github/workflows/deploy-te7-cloudflare-preview.yml`. It is a manual workflow dispatch restricted to `te7/multiplayer-audit-hardening`; it can deploy either a solo-only static Pages preview or an online Worker+Pages preview. It never applies Supabase migrations.

**Solo preview (Cloudflare Pages only)** requires:
- GitHub Actions secret `CLOUDFLARE_API_TOKEN` with Account Settings:Read and Cloudflare Pages:Edit.
- GitHub Actions secret `CLOUDFLARE_ACCOUNT_ID`.

It builds the two game HTML pages with no Worker URL. The guest solo mode works without Supabase account or social RPCs; online room controls will show the Worker-not-configured message.

**Online preview (Worker + Pages)** additionally requires:
- GitHub Actions secret `SUPABASE_SERVICE_ROLE_KEY` (legacy service_role JWT key; set it only in GitHub Secrets, never in chat or repository files).
- GitHub Actions variable `CLOUDFLARE_WORKERS_SUBDOMAIN` containing the account's `workers.dev` subdomain only.
- Cloudflare Workers Scripts:Edit permission on the API token.

The online preview deploys to `tiyan-eclipse-room-transport-preview` and `tiyan-eclipse-game-preview`. Do not run online preview until the TE7 database migrations are approved and applied in the correct order; current production does not have the required Phase 1/2 RPCs. It is not run automatically and has not been run because no Cloudflare account/API credentials are connected to this session. The service-role key must not be pasted into a GitHub issue, pull-request comment or chat message.

### Latest CI and deployment readiness (run #116)

- GitHub Actions run #114 completed successfully on the branch head after adding the solo/online manual preview workflow and deterministic spawn/reconnect assertions.
- The manual workflow exposes `solo-preview` and `online-preview`; it is not automatic and no Cloudflare deployment has been run.
- The production database catalog audit above remains the blocker to signed-in online play. Production migrations remain unapplied.
