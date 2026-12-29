-- TIYAN-ECLIPSE: move realtime movement out of Supabase Edge Functions.
-- Apply only after the Cloudflare Worker and matching client are deployed/tested.
-- This migration changes TE7 RPC execution privileges only.

-- The old player movement RPC is no longer a client/Edge Function transport.
revoke execute on function public.te7_apply_player_move(uuid, uuid, real, real, boolean)
  from public, anon, authenticated, service_role;

-- Clients must never submit their own match result.
revoke execute on function public.te7_finish_room(uuid, text)
  from public, anon, authenticated, service_role;

-- The Cloudflare Durable Object submits only the server-determined reason.
revoke execute on function public.te7_server_finish_round(uuid, text)
  from public, anon, authenticated;
grant execute on function public.te7_server_finish_round(uuid, text)
  to service_role;
