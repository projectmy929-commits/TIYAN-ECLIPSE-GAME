# TIYAN-ECLIPSE 7 — Multiplayer Audit

Audit date: 2026-12-30  
Target Supabase project: Mechanical-PAHU-Hub  
Scope: read-only inspection. No PAHU tables, policies, data, or Edge Functions were changed.

## Current backend inventory

The project already contains an isolated `te7_` multiplayer schema:

- `te7_profiles` — profile and permanent 12-digit UID
- `te7_friend_requests` and `te7_friendships`
- `te7_rooms` and `te7_room_members`
- `te7_room_invites`
- `te7_game_state`
- `te7_player_states`

All eight tables have Row Level Security enabled. Current row counts for all eight tables were zero at audit time. The auth.users table also reported zero users.

The UID sequence is configured for 12-digit values (100000000000–999999999999), and an auth.users insert trigger creates a TE7 profile. Duo rooms are capped at 2 players; squad rooms are capped at 8. Realtime publication includes room, member, game-state, invite, and player-state tables.

## Frontend inventory

The repository currently contains `index.html` and `runner-vs-hunter.html`. Both include a Three.js mobile game, email/password sign-up and sign-in, UID lookup, friend requests, room creation/join, role selection, ready state, room invites, and Realtime subscriptions.

The frontend uses a Supabase publishable key, not a service-role key. The publishable key is designed for client use; database access must remain protected by RLS.

## Findings requiring remediation

1. **Client-trusted movement:** the browser writes its own x/z position and energy directly to `te7_player_states`. Database range checks constrain values, but do not validate movement speed or gameplay legality.
2. **Client-trusted match completion:** the authenticated client can call `te7_finish_room(p_room, p_result)` with a client-provided result. This is not server-authoritative.
3. **Social features incomplete:** no complete UI/API flow was found for cancelling outgoing requests, removing friends, blocking/reporting players, or account recovery.
4. **Profile controls incomplete:** avatar management and a complete profile-edit flow are not present.
5. **Room lifecycle incomplete:** leave-room, disconnect/reconnect policy, expiry/cleanup, and moderation controls need explicit implementation and tests.
6. **Security lint warnings:** five RLS init-plan warnings and eight authenticated-executable SECURITY DEFINER function warnings were reported. SECURITY DEFINER is not automatically a vulnerability; each function's auth checks, search_path, grants, and intended caller need review before changing privileges.
7. **Performance:** the browser sends player-state updates approximately every 120 ms. This should be rate-limited and load-tested before public use.

## Test evidence

Read-only checks completed:
- Project status: ACTIVE_HEALTHY.
- Eight TE7 tables found; RLS enabled on all.
- TE7 table row counts: zero at audit time.
- Auth user count: zero at audit time.
- Realtime publication membership checked.
- TE7 constraints, indexes, policies, triggers, and RPC definitions inspected.
- Supabase security/performance/health issue scan completed.

Not yet tested:
- Real account registration and recovery.
- Two-device 1v1.
- Multi-account squad match.
- Realtime movement under network loss.
- Server-side movement and result validation.
- Android device performance and touch behavior.

No feature is marked complete based only on schema inspection. A two-device acceptance test requires two real test accounts and two devices/browsers.

## Safe next implementation sequence

1. Keep all new database objects under the `te7_` prefix and do not alter PAHU resources.
2. Add server-validated movement and server-derived match outcomes; revoke direct authenticated access to client-controlled result submission.
3. Add missing social and room lifecycle functions with narrowly scoped RLS and rate limits.
4. Update both game entry files to use the hardened API.
5. Run static checks and backend policy tests, then perform two-account and Android-device tests.
6. Merge the feature branch only after evidence is recorded.
