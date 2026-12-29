-- Isolated TIYAN-ECLIPSE multiplayer hardening.
-- This migration touches only te7_* objects; it does not alter PAHU resources.

-- Authenticated clients must not write authoritative movement or member state directly.
drop policy if exists te7_player_states_insert_self on public.te7_player_states;
drop policy if exists te7_player_states_update_self on public.te7_player_states;
drop policy if exists te7_members_update_self on public.te7_room_members;
drop policy if exists te7_requests_receiver_update on public.te7_friend_requests;

revoke insert, update on public.te7_player_states from public, anon, authenticated;
revoke update on public.te7_room_members from public, anon, authenticated;
revoke update on public.te7_friend_requests from public, anon, authenticated;
revoke update on public.te7_profiles from public, anon, authenticated;
grant update(display_name, last_seen_at) on public.te7_profiles to authenticated;

-- Avoid per-row auth.uid() evaluation in the TE7 policies flagged by the linter.
drop policy if exists te7_requests_read on public.te7_friend_requests;
create policy te7_requests_read on public.te7_friend_requests
for select to authenticated
using (sender_id = (select auth.uid()) or receiver_id = (select auth.uid()));

drop policy if exists te7_requests_send on public.te7_friend_requests;
create policy te7_requests_send on public.te7_friend_requests
for insert to authenticated
with check (
  sender_id = (select auth.uid())
  and receiver_id <> (select auth.uid())
  and status = 'pending'
);

drop policy if exists te7_friendships_read on public.te7_friendships;
create policy te7_friendships_read on public.te7_friendships
for select to authenticated
using (user_low = (select auth.uid()) or user_high = (select auth.uid()));

drop policy if exists te7_profiles_update_self on public.te7_profiles;
create policy te7_profiles_update_self on public.te7_profiles
for update to authenticated
using (user_id = (select auth.uid()))
with check (user_id = (select auth.uid()));

create or replace function public.te7_set_room_member_state(
  p_room uuid,
  p_role text,
  p_ready boolean
)
returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_status text;
begin
  if auth.uid() is null then raise exception 'Sign in required'; end if;
  if p_role is null or p_role not in ('runner', 'hunter') then
    raise exception 'Invalid role';
  end if;

  select status into v_status
  from public.te7_rooms
  where id = p_room
  for update;
  if not found or v_status <> 'waiting' then
    raise exception 'Room is not accepting lobby changes';
  end if;

  update public.te7_room_members
  set player_role = p_role, is_ready = coalesce(p_ready, false)
  where room_id = p_room and user_id = auth.uid();
  if not found then raise exception 'Room membership required'; end if;
  return true;
end;
$function$;

revoke execute on function public.te7_set_room_member_state(uuid, text, boolean) from public, anon;
grant execute on function public.te7_set_room_member_state(uuid, text, boolean) to authenticated;

-- Atomic per-player movement validation. Only the server Edge Function can invoke this.
create or replace function public.te7_apply_player_move(
  p_room uuid,
  p_user uuid,
  p_x real,
  p_z real,
  p_sprint boolean
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_role text;
  v_room_status text;
  v_phase text;
  v_old_x real := 0;
  v_old_z real := 0;
  v_old_energy real := 100;
  v_old_updated timestamptz := clock_timestamp() - interval '160 milliseconds';
  v_elapsed double precision;
  v_dt double precision;
  v_sprint boolean;
  v_speed double precision;
  v_energy real;
  v_dx double precision;
  v_dz double precision;
  v_len2 double precision;
  v_a double precision;
  v_r double precision;
  v_ox double precision;
  v_oz double precision;
  v_t double precision;
  v_i integer;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Service role required';
  end if;
  if p_room is null or p_user is null or p_x is null or p_z is null
     or abs(p_x) > 46 or abs(p_z) > 46 then
    raise exception 'Invalid movement payload';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_room::text || ':' || p_user::text, 0));

  select r.status, m.player_role
    into v_room_status, v_role
  from public.te7_rooms r
  join public.te7_room_members m on m.room_id = r.id
  where r.id = p_room and m.user_id = p_user;

  if not found then raise exception 'Room membership required'; end if;
  if v_room_status <> 'playing' then raise exception 'Match is not active'; end if;

  select state->>'phase' into v_phase
  from public.te7_game_state where room_id = p_room;
  if coalesce(v_phase, '') <> 'playing' then raise exception 'Match is not active'; end if;

  select x, z, energy, updated_at
    into v_old_x, v_old_z, v_old_energy, v_old_updated
  from public.te7_player_states
  where room_id = p_room and user_id = p_user
  for update;
  if not found then
    v_old_x := 0;
    v_old_z := 0;
    v_old_energy := 100;
    v_old_updated := clock_timestamp() - interval '160 milliseconds';
  end if;

  v_elapsed := extract(epoch from clock_timestamp() - v_old_updated);
  -- A backgrounded or briefly disconnected client must not become permanently
  -- movement-locked. Clamp the elapsed interval after idle; never grant a large jump.
  if v_elapsed > 3 then
    v_elapsed := 0.16;
  end if;
  if v_elapsed < 0.09 then
    return jsonb_build_object('ok', false, 'reason', 'rate_limited',
      'x', v_old_x, 'z', v_old_z, 'energy', v_old_energy);
  end if;

  v_dt := greatest(0.08, least(v_elapsed, 0.35));
  v_sprint := coalesce(p_sprint, false) and v_old_energy > 1;
  v_speed := case when v_sprint then 8.8 else 5.1 end;
  v_dx := p_x - v_old_x;
  v_dz := p_z - v_old_z;

  if sqrt(v_dx * v_dx + v_dz * v_dz) > v_speed * v_dt + 0.85 then
    return jsonb_build_object('ok', false, 'reason', 'movement_rejected',
      'x', v_old_x, 'z', v_old_z, 'energy', v_old_energy);
  end if;

  v_len2 := v_dx * v_dx + v_dz * v_dz;
  for v_i in 0..21 loop
    v_a := v_i * 2.4;
    v_r := 8 + (v_i % 5) * 3;
    v_ox := cos(v_a) * v_r;
    v_oz := sin(v_a) * v_r;
    if v_len2 = 0 then
      v_t := 0;
    else
      v_t := greatest(0, least(1,
        ((v_ox - v_old_x) * v_dx + (v_oz - v_old_z) * v_dz) / v_len2));
    end if;
    if sqrt(power(v_old_x + v_t * v_dx - v_ox, 2)
          + power(v_old_z + v_t * v_dz - v_oz, 2)) < 1.65 then
      return jsonb_build_object('ok', false, 'reason', 'obstacle',
        'x', v_old_x, 'z', v_old_z, 'energy', v_old_energy);
    end if;
  end loop;

  v_energy := greatest(0, least(100,
    v_old_energy + (case when v_sprint then -34 else 16 end) * v_dt));

  insert into public.te7_player_states(room_id, user_id, x, z, energy, player_role, updated_at)
  values(p_room, p_user, p_x, p_z, v_energy, v_role, clock_timestamp())
  on conflict (room_id, user_id) do update
    set x = excluded.x, z = excluded.z, energy = excluded.energy,
        player_role = excluded.player_role, updated_at = excluded.updated_at;

  return jsonb_build_object('ok', true, 'x', p_x, 'z', p_z,
    'energy', v_energy, 'role', v_role);
end;
$function$;

revoke execute on function public.te7_apply_player_move(uuid, uuid, real, real, boolean) from public, anon, authenticated;
grant execute on function public.te7_apply_player_move(uuid, uuid, real, real, boolean) to service_role;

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
  set state = jsonb_build_object('phase', 'finished', 'result', v_result, 'finished_at', now()),
      revision = revision + 1,
      updated_by = null,
      updated_at = now()
  where room_id = p_room;

  update public.te7_room_members
  set player_role = case when player_role = 'runner' then 'hunter' else 'runner' end,
      is_ready = false
  where room_id = p_room;

  update public.te7_rooms set status = 'waiting' where id = p_room;

  return jsonb_build_object('finished', true, 'result', v_result);
end;
$function$;

revoke execute on function public.te7_server_finish_round(uuid, text) from public, anon, authenticated;
grant execute on function public.te7_server_finish_round(uuid, text) to service_role;

-- Disable the legacy client-supplied result RPC.
revoke execute on function public.te7_finish_room(uuid, text) from public, anon, authenticated;
revoke execute on function public.te7_finish_room(uuid, text) from public, anon, authenticated, service_role;
