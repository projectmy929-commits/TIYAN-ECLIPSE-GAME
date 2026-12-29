# TIYAN-ECLIPSE 7 — Cloudflare room transport

This folder contains the separate Cloudflare Worker and one SQLite-backed Durable Object per Supabase room. It is a source/configuration delivery only: it is not deployed from this repository automatically.

## Architecture

- Cloudflare Pages serves the built static game files from `dist/`.
- The Worker at `cloudflare/worker/src/index.js` handles `/room/{room UUID}` WebSocket upgrades.
- Each room UUID maps to one Durable Object via `ROOMS.idFromName(roomId)`.
- The browser offers `te7.v1` plus a short-lived-at-use Supabase access token in a secondary WebSocket subprotocol. The Worker verifies the token through Supabase Auth, confirms active room membership and role through the Supabase Data API using a server-only secret, checks the current room's block relationships, then strips the bearer protocol before forwarding the request to the Durable Object.
- Durable Object WebSockets use the Hibernation API, attachments for live player state, and a single alarm per match for the 90-second timeout.
- Movement goes directly over the room WebSocket. It is not written to `te7_player_states` and does not use Supabase Realtime Broadcast.
- On capture/timeout the Durable Object calls `te7_server_finish_round` with its server-only Supabase service-role secret. Clients cannot call that RPC.

## Cloudflare Worker setup (free plan)

1. Create or connect a Cloudflare account and deploy from the repository root using Wrangler:
   `npx wrangler deploy`.
2. Set the Worker secret:
   `npx wrangler secret put SUPABASE_SERVICE_ROLE_KEY`
   Paste the existing project's service-role secret only into the secret prompt. Never add it to Git, HTML, `wrangler.toml`, Pages build variables, or browser storage.
3. Keep the non-secret `SUPABASE_URL` and `SUPABASE_PUBLISHABLE_KEY` in `wrangler.toml`.
4. Configure the Cloudflare Pages Git project with build command `node scripts/build-cloudflare-pages.mjs` and output directory `dist`.
5. Set the Pages build environment variable `TE7_ROOM_WORKER_URL` to the deployed Worker URL, for example `https://tiyan-eclipse-room-transport.<your-workers-subdomain>.workers.dev`, then redeploy Pages. This is a public endpoint, not a secret.
6. Check `https://<your-worker-url>/health`; it should report `te7-room-transport`.

No account-specific subdomain or secret is embedded in the game source. The Pages build step injects the public Worker URL into the built HTML.

## Free-tier accounting — read before public play

Cloudflare's current official Durable Objects pricing says the Free plan includes 100,000 DO requests/day. Incoming WebSocket messages are counted at 20:1 for billing-only purposes; outgoing WebSocket messages are free; the initial WebSocket connection is a request. SQLite-backed DOs are the supported backend on Workers Free. See the pricing links in the project audit.

The game sends at most 10 changed-position updates per second per active player. This is not a guarantee that every 2–8-player room fits a free account's daily quota:

- 1v1, both players continuously moving at 10 updates/sec: 20 incoming messages/sec ÷ 20 = 1 billed request/sec, about 86,400 DO requests/day, plus initial connects and other DO traffic.
- 8 players at 10 updates/sec: 80 incoming messages/sec ÷ 20 = 4 billed requests/sec, about 345,600 DO requests/day for a continuously active full-squad room.

All rooms in the account share the daily quota. Use short controlled sessions and monitor usage; free quota exhaustion can stop new DO operations. Hibernation avoids idle duration charges, but does not make incoming messages free.

## Match-result migration order

The Worker expects the TE7 migrations that define the room/social tables and `te7_server_finish_round`. Before production:
1. validate and apply the existing TE7 migrations in order in an isolated database;
2. deploy the Worker and Pages client;
3. apply `20261230180000_te7_durable_object_result_only.sql` to revoke the old client movement/result RPCs and retain service-role-only round finalization;
4. test two separate accounts and two physical devices;
5. only then consider a controlled production rollout.

The user specifically asked not to modify PAHU. The SQL here references only TE7 objects. No production migration is applied by this source change.
