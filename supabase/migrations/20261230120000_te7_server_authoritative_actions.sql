-- Isolated TIYAN-ECLIPSE multiplayer hardening.
-- This migration touches only te7_* objects; it does not alter PAHU resources.

drop policy if exists te7_player_states_insert_self on public.te7_player_states;
drop policy if exists te7_player_states_update_self on public.te7_player_states;

create or replace function public.te7_server_finish_round(p_room uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_state jsonb;
  v_result text;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Service role required';
  end if;
  if p_reason is null or p_reason not in ('capture', 'timeout') then
    raise exception 'Invalid finish reason';
  end if;

  select state into v_state
  from public.te7_game_state
  where room_id = p_room
  for update;

  if not found or v_state->>'phase' <> 'playing' then
    return jsonb_build_object('finished', false);
  end if;

  v_result := case
    when p_reason = 'capture' then 'Hunter caught Runner'
    else 'Runner survived the round'
  end;

  update public.te7_game_state
  set state = jsonb_build_object(
        'phase', 'finished',
        'result', v_result,
        'finished_at', now()
      ),
      revision = revision + 1,
      updated_by = null,
      updated_at = now()
  where room_id = p_room;

  update public.te7_room_members
  set player_role = case when player_role = 'runner' then 'hunter' else 'runner' end,
      is_ready = false
  where room_id = p_room;

  update public.te7_rooms
  set status = 'waiting'
  where id = p_room;

  return jsonb_build_object('finished', true, 'result', v_result);
end;
$function$;

revoke execute on function public.te7_server_finish_round(uuid, text) from public, anon, authenticated;
grant execute on function public.te7_server_finish_round(uuid, text) to service_role;

-- Disable the legacy client-supplied result RPC. The server function above is the only
-- supported round-finalization path after the matching frontend is deployed.
revoke execute on function public.te7_finish_room(uuid, text) from public, anon, authenticated;
grant execute on function public.te7_finish_room(uuid, text) to service_role;
