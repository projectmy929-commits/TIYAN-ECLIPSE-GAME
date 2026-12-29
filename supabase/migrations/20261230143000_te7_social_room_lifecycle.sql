-- TIYAN-ECLIPSE 7 social controls and room lifecycle.
-- Every object and policy in this migration is TE7-prefixed and isolated from PAHU.

create table if not exists public.te7_blocks (
  blocker_id uuid not null references auth.users(id) on delete cascade,
  blocked_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  constraint te7_blocks_not_self check (blocker_id <> blocked_id)
);
alter table public.te7_blocks enable row level security;
drop policy if exists te7_blocks_read_self on public.te7_blocks;
create policy te7_blocks_read_self on public.te7_blocks
for select to authenticated
using (blocker_id = (select auth.uid()));

create table if not exists public.te7_player_reports (
  id uuid primary key default gen_random_uuid(),
  reporter_id uuid not null references auth.users(id) on delete cascade,
  reported_id uuid not null references auth.users(id) on delete cascade,
  category text not null check (category in ('harassment','cheating','spam','inappropriate_name','other')),
  details text not null default '',
  status text not null default 'open' check (status in ('open','reviewing','closed')),
  created_at timestamptz not null default now(),
  constraint te7_reports_not_self check (reporter_id <> reported_id),
  constraint te7_report_details_length check (char_length(details) <= 500)
);
alter table public.te7_player_reports enable row level security;
drop policy if exists te7_reports_read_own on public.te7_player_reports;
create policy te7_reports_read_own on public.te7_player_reports
for select to authenticated
using (reporter_id = (select auth.uid()));

alter table public.te7_rooms
  add column if not exists expires_at timestamptz default (now() + interval '30 minutes');
create index if not exists te7_rooms_expiry_idx
  on public.te7_rooms(expires_at) where status = 'waiting';

-- Friend requests can be cancelled only by their sender.
create or replace function public.te7_cancel_friend_request(p_request uuid)
returns boolean language plpgsql security definer
set search_path = public, pg_temp
as $function$
begin
  if auth.uid() is null then raise exception 'Sign in required'; end if;
  delete from public.te7_friend_requests
  where id = p_request and sender_id = auth.uid() and status = 'pending';
  return found;
end;
$function$;

create or replace function public.te7_remove_friend(p_friend uuid)
returns boolean language plpgsql security definer
set search_path = public, pg_temp
as $function$
declare v_user uuid := auth.uid();
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  if p_friend is null or p_friend = v_user then raise exception 'Invalid friend'; end if;
  delete from public.te7_friendships
  where user_low = least(v_user,p_friend) and user_high = greatest(v_user,p_friend);
  delete from public.te7_friend_requests
  where (sender_id=v_user and receiver_id=p_friend)
     or (sender_id=p_friend and receiver_id=v_user);
  return found;
end;
$function$;

create or replace function public.te7_block_player(p_player uuid)
returns boolean language plpgsql security definer
set search_path = public, pg_temp
as $function$
declare v_user uuid := auth.uid();
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  if p_player is null or p_player = v_user then raise exception 'Invalid player'; end if;
  insert into public.te7_blocks(blocker_id,blocked_id)
  values(v_user,p_player) on conflict do nothing;
  delete from public.te7_friendships
  where user_low=least(v_user,p_player) and user_high=greatest(v_user,p_player);
  delete from public.te7_friend_requests
  where (sender_id=v_user and receiver_id=p_player)
     or (sender_id=p_player and receiver_id=v_user);
  delete from public.te7_room_invites
  where (sender_id=v_user and receiver_id=p_player)
     or (sender_id=p_player and receiver_id=v_user);
  return true;
end;
$function$;

create or replace function public.te7_unblock_player(p_player uuid)
returns boolean language plpgsql security definer
set search_path = public, pg_temp
as $function$
begin
  if auth.uid() is null then raise exception 'Sign in required'; end if;
  delete from public.te7_blocks
  where blocker_id=auth.uid() and blocked_id=p_player;
  return found;
end;
$function$;

create or replace function public.te7_report_player(
  p_player uuid,
  p_category text,
  p_details text default ''
)
returns uuid language plpgsql security definer
set search_path = public, pg_temp
as $function$
declare v_id uuid;
begin
  if auth.uid() is null then raise exception 'Sign in required'; end if;
  if p_player is null or p_player=auth.uid() then raise exception 'Invalid player'; end if;
  if p_category not in ('harassment','cheating','spam','inappropriate_name','other') then
    raise exception 'Invalid report category';
  end if;
  if char_length(coalesce(p_details,'')) > 500 then raise exception 'Report is too long'; end if;
  insert into public.te7_player_reports(reporter_id,reported_id,category,details)
  values(auth.uid(),p_player,p_category,coalesce(p_details,''))
  returning id into v_id;
  return v_id;
end;
$function$;

create or replace function public.te7_leave_room(p_room uuid)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp
as $function$
declare
  v_user uuid := auth.uid();
  v_host uuid;
  v_status text;
  v_next_host uuid;
  v_remaining integer;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  perform pg_advisory_xact_lock(hashtextextended(v_user::text || ':te7-room-membership',0));
  select host_id,status into v_host,v_status
  from public.te7_rooms where id=p_room for update;
  if not found then return jsonb_build_object('left',false,'reason','room_not_found'); end if;

  delete from public.te7_room_members
  where room_id=p_room and user_id=v_user;
  if not found then return jsonb_build_object('left',false,'reason','not_a_member'); end if;

  delete from public.te7_player_states
  where room_id=p_room and user_id=v_user;
  delete from public.te7_room_invites
  where room_id=p_room and (sender_id=v_user or receiver_id=v_user);

  select count(*) into v_remaining
  from public.te7_room_members where room_id=p_room;

  if v_remaining=0 then
    update public.te7_rooms set status='closed' where id=p_room;
    delete from public.te7_game_state where room_id=p_room;
    return jsonb_build_object('left',true,'closed',true);
  end if;

  if v_host=v_user then
    select user_id into v_next_host
    from public.te7_room_members
    where room_id=p_room
    order by joined_at,user_id
    limit 1;
    update public.te7_rooms set host_id=v_next_host where id=p_room;
  end if;

  return jsonb_build_object('left',true,'closed',false,'new_host',v_next_host);
end;
$function$;

-- Service-role-only expiry cleanup. It closes stale waiting rooms without deleting history.
create or replace function public.te7_expire_waiting_rooms()
returns integer language plpgsql security definer
set search_path = public, pg_temp
as $function$
declare v_count integer;
begin
  if coalesce(auth.role(),'') <> 'service_role' then
    raise exception 'Service role required';
  end if;
  update public.te7_rooms
  set status='closed'
  where status='waiting' and expires_at is not null and expires_at < now();
  get diagnostics v_count = row_count;
  return v_count;
end;
$function$;

revoke execute on function public.te7_cancel_friend_request(uuid) from public, anon;
revoke execute on function public.te7_remove_friend(uuid) from public, anon;
revoke execute on function public.te7_block_player(uuid) from public, anon;
revoke execute on function public.te7_unblock_player(uuid) from public, anon;
revoke execute on function public.te7_report_player(uuid,text,text) from public, anon;
revoke execute on function public.te7_leave_room(uuid) from public, anon;
revoke execute on function public.te7_expire_waiting_rooms() from public, anon, authenticated;
grant execute on function public.te7_cancel_friend_request(uuid) to authenticated;
grant execute on function public.te7_remove_friend(uuid) to authenticated;
grant execute on function public.te7_block_player(uuid) to authenticated;
grant execute on function public.te7_unblock_player(uuid) to authenticated;
grant execute on function public.te7_report_player(uuid,text,text) to authenticated;
grant execute on function public.te7_leave_room(uuid) to authenticated;
grant execute on function public.te7_expire_waiting_rooms() to service_role;


-- ---------------------------------------------------------------------------
-- Phase 2 audit fixes: server-only writes, block enforcement, lifecycle safety.
-- All database objects remain under the te7_ prefix. No PAHU object is changed.
-- ---------------------------------------------------------------------------

-- Pending pairs/invites must be idempotent under repeated taps and concurrent calls.
create unique index if not exists te7_friend_requests_pending_pair_uidx
  on public.te7_friend_requests
  (least(sender_id, receiver_id), greatest(sender_id, receiver_id))
  where status = 'pending';
create unique index if not exists te7_room_invites_pending_recipient_uidx
  on public.te7_room_invites(room_id, receiver_id)
  where status = 'pending';
create index if not exists te7_player_reports_reporter_created_idx
  on public.te7_player_reports(reporter_id, created_at desc);
create index if not exists te7_friend_requests_sender_created_idx
  on public.te7_friend_requests(sender_id, created_at desc);
create index if not exists te7_friend_requests_receiver_created_idx
  on public.te7_friend_requests(receiver_id, created_at desc);
create index if not exists te7_room_members_user_joined_idx
  on public.te7_room_members(user_id, joined_at desc);
create index if not exists te7_blocks_reverse_lookup_idx
  on public.te7_blocks(blocked_id, blocker_id);
create index if not exists te7_room_invites_receiver_created_idx
  on public.te7_room_invites(receiver_id, created_at desc);

-- Never allow direct API writes to social state. SECURITY DEFINER RPCs below
-- validate auth.uid() and perform narrowly scoped writes.
drop policy if exists te7_requests_send on public.te7_friend_requests;
revoke insert, update, delete on public.te7_friend_requests from public, anon, authenticated;
revoke insert, update, delete on public.te7_friendships,
  public.te7_rooms, public.te7_room_members,
  public.te7_game_state, public.te7_player_states
  from public, anon, authenticated;
revoke insert, update, delete on public.te7_room_invites from public, anon, authenticated;
revoke insert, update, delete on public.te7_blocks from public, anon, authenticated;
revoke insert, update, delete on public.te7_player_reports from public, anon, authenticated;
grant select on public.te7_friend_requests, public.te7_room_invites,
  public.te7_blocks, public.te7_player_reports to authenticated;

-- Server-owned extensible records. Client reads are scoped; writes are reserved
-- for future service-role endpoints and are not exposed through the Data API.
create table if not exists public.te7_match_history (
  id uuid primary key default gen_random_uuid(),
  room_id uuid references public.te7_rooms(id) on delete set null,
  mode text not null check (mode in ('duo','squad')),
  outcome text not null default 'completed'
    check (outcome in ('completed','abandoned','cancelled')),
  summary jsonb not null default '{}'::jsonb
    check (jsonb_typeof(summary) = 'object'),
  completed_at timestamptz not null default now()
);
create table if not exists public.te7_match_participants (
  match_id uuid not null references public.te7_match_history(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  player_role text not null check (player_role in ('runner','hunter')),
  result text not null default 'played',
  stats jsonb not null default '{}'::jsonb
    check (jsonb_typeof(stats) = 'object'),
  primary key (match_id,user_id)
);
create table if not exists public.te7_player_achievements (
  user_id uuid not null references auth.users(id) on delete cascade,
  achievement_key text not null check (char_length(achievement_key) between 1 and 64),
  progress integer not null default 0 check (progress >= 0),
  unlocked_at timestamptz,
  metadata jsonb not null default '{}'::jsonb
    check (jsonb_typeof(metadata) = 'object'),
  primary key (user_id,achievement_key)
);
create table if not exists public.te7_room_objectives (
  room_id uuid not null references public.te7_rooms(id) on delete cascade,
  objective_key text not null check (char_length(objective_key) between 1 and 64),
  team_key text not null default 'squad',
  progress integer not null default 0 check (progress >= 0),
  target integer not null default 1 check (target > 0),
  status text not null default 'active' check (status in ('active','completed','cancelled')),
  state jsonb not null default '{}'::jsonb check (jsonb_typeof(state) = 'object'),
  updated_at timestamptz not null default now(),
  primary key (room_id,objective_key)
);
create table if not exists public.te7_seasons (
  id uuid primary key default gen_random_uuid(),
  season_key text not null unique check (char_length(season_key) between 1 and 48),
  title text not null check (char_length(title) between 1 and 80),
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  status text not null default 'scheduled' check (status in ('scheduled','active','ended')),
  config jsonb not null default '{}'::jsonb check (jsonb_typeof(config) = 'object'),
  check (ends_at > starts_at)
);
create table if not exists public.te7_player_activity (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  activity_key text not null check (char_length(activity_key) between 1 and 48),
  visibility text not null default 'friends' check (visibility in ('private','friends')),
  payload jsonb not null default '{}'::jsonb check (jsonb_typeof(payload) = 'object'),
  created_at timestamptz not null default now()
);
create index if not exists te7_player_activity_user_created_idx
  on public.te7_player_activity(user_id,created_at desc);

alter table public.te7_match_history enable row level security;
alter table public.te7_match_participants enable row level security;
alter table public.te7_player_achievements enable row level security;
alter table public.te7_room_objectives enable row level security;
alter table public.te7_seasons enable row level security;
alter table public.te7_player_activity enable row level security;

drop policy if exists te7_match_participants_read_self on public.te7_match_participants;
create policy te7_match_participants_read_self on public.te7_match_participants
  for select to authenticated using (user_id = (select auth.uid()));
drop policy if exists te7_match_history_read_participant on public.te7_match_history;
create policy te7_match_history_read_participant on public.te7_match_history
  for select to authenticated using (
    exists (select 1 from public.te7_match_participants mp
            where mp.match_id = id and mp.user_id = (select auth.uid()))
  );
drop policy if exists te7_achievements_read_self on public.te7_player_achievements;
create policy te7_achievements_read_self on public.te7_player_achievements
  for select to authenticated using (user_id = (select auth.uid()));
drop policy if exists te7_objectives_read_room_members on public.te7_room_objectives;
create policy te7_objectives_read_room_members on public.te7_room_objectives
  for select to authenticated using (
    exists (select 1 from public.te7_room_members rm
            where rm.room_id = public.te7_room_objectives.room_id
              and rm.user_id = (select auth.uid()))
  );
drop policy if exists te7_seasons_read_authenticated on public.te7_seasons;
create policy te7_seasons_read_authenticated on public.te7_seasons
  for select to authenticated using (true);
drop policy if exists te7_activity_read_self_or_friends on public.te7_player_activity;
create policy te7_activity_read_self_or_friends on public.te7_player_activity
  for select to authenticated using (
    user_id = (select auth.uid())
    or (visibility = 'friends' and exists (
      select 1 from public.te7_friendships f
      where f.user_low = least(user_id,(select auth.uid()))
        and f.user_high = greatest(user_id,(select auth.uid()))
    ))
  );

revoke all on public.te7_match_history, public.te7_match_participants,
  public.te7_player_achievements, public.te7_room_objectives,
  public.te7_seasons, public.te7_player_activity from public, anon, authenticated;
grant select on public.te7_match_history, public.te7_match_participants,
  public.te7_player_achievements, public.te7_room_objectives,
  public.te7_seasons, public.te7_player_activity to authenticated;

-- Explicitly pin SECURITY DEFINER lookup paths and remove accidental PUBLIC/anon
-- execution. SECURITY DEFINER owners remain postgres; each callable RPC checks uid.
alter function public.te7_cancel_friend_request(uuid)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_remove_friend(uuid)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_block_player(uuid)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_unblock_player(uuid)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_report_player(uuid,text,text)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_leave_room(uuid)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_expire_waiting_rooms()
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_accept_friend_request(uuid)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_decline_friend_request(uuid)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_accept_room_invite(uuid,text)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_send_room_invite(uuid,uuid)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_join_room(text,text)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_create_room(text,text)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_start_room(uuid)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_handle_new_user()
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_set_room_member_state(uuid,text,boolean)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_apply_player_move(uuid,uuid,real,real,boolean)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
alter function public.te7_server_finish_round(uuid,text)
  set search_path = pg_catalog, public, auth, private, extensions, pg_temp;
revoke execute on function public.te7_expire_waiting_rooms() from public, anon, authenticated;

-- Send requests only through a server-validated RPC. The pair lock + partial unique
-- index makes repeated taps and simultaneous opposite-direction requests deterministic.
create or replace function public.te7_send_friend_request(p_player uuid)
returns uuid language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare
  v_user uuid := auth.uid();
  v_id uuid;
  v_sender uuid;
  v_count integer;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  if p_player is null or p_player = v_user then raise exception 'Invalid player'; end if;
  if not exists(select 1 from auth.users where id = p_player) then
    raise exception 'Player not found';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(least(v_user,p_player)::text || ':' ||
    greatest(v_user,p_player)::text,0));
  if exists(select 1 from public.te7_blocks b
            where (b.blocker_id=v_user and b.blocked_id=p_player)
               or (b.blocker_id=p_player and b.blocked_id=v_user)) then
    raise exception 'Friend request unavailable';
  end if;
  if exists(select 1 from public.te7_friendships f
            where f.user_low=least(v_user,p_player) and f.user_high=greatest(v_user,p_player)) then
    raise exception 'Already friends';
  end if;
  select count(*) into v_count from public.te7_friend_requests
  where sender_id=v_user and status='pending'
    and created_at > now() - interval '1 hour';
  if v_count >= 20 then raise exception 'Friend request limit reached; try later'; end if;
  select id,sender_id into v_id,v_sender from public.te7_friend_requests
  where status='pending'
    and ((sender_id=v_user and receiver_id=p_player)
      or (sender_id=p_player and receiver_id=v_user))
  for update;
  if found then
    if v_sender=p_player then
      raise exception 'This player already sent you a request; check incoming requests';
    end if;
    return v_id;
  end if;
  insert into public.te7_friend_requests(sender_id,receiver_id,status)
  values(v_user,p_player,'pending') returning id into v_id;
  return v_id;
end;
$function$;


create or replace function public.te7_accept_friend_request(p_request uuid)
returns boolean language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare v_user uuid := auth.uid(); v_sender uuid; v_receiver uuid;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  -- Acquire the same canonical pair lock as send/block/remove before locking the request row.
  select sender_id,receiver_id into v_sender,v_receiver
    from public.te7_friend_requests
    where id=p_request and receiver_id=v_user and status='pending';
  if not found then raise exception 'Request not found or already handled'; end if;
  perform pg_advisory_xact_lock(hashtextextended(least(v_user,v_sender)::text || ':' ||
    greatest(v_user,v_sender)::text,0));
  select sender_id,receiver_id into v_sender,v_receiver
    from public.te7_friend_requests
    where id=p_request and receiver_id=v_user and status='pending'
    for update;
  if not found then raise exception 'Request not found or already handled'; end if;
  if exists(select 1 from public.te7_blocks b
            where (b.blocker_id=v_user and b.blocked_id=v_sender)
               or (b.blocker_id=v_sender and b.blocked_id=v_user)) then
    raise exception 'Friend request unavailable because one player is blocked';
  end if;
  update public.te7_friend_requests set status='accepted'
    where id=p_request and receiver_id=v_user and status='pending';
  insert into public.te7_friendships(user_low,user_high)
    values(least(v_sender,v_receiver),greatest(v_sender,v_receiver))
    on conflict do nothing;
  return true;
end;
$function$;


create or replace function public.te7_decline_friend_request(p_request uuid)
returns boolean language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
begin
  if auth.uid() is null then raise exception 'Sign in required'; end if;
  update public.te7_friend_requests set status='declined'
  where id=p_request and receiver_id=auth.uid() and status='pending';
  return found;
end;
$function$;

create or replace function public.te7_remove_friend(p_friend uuid)
returns boolean language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare v_user uuid := auth.uid(); v_friend_rows integer; v_request_rows integer;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  if p_friend is null or p_friend=v_user then raise exception 'Invalid friend'; end if;
  perform pg_advisory_xact_lock(hashtextextended(least(v_user,p_friend)::text || ':' ||
    greatest(v_user,p_friend)::text,0));
  delete from public.te7_friendships
  where user_low=least(v_user,p_friend) and user_high=greatest(v_user,p_friend);
  get diagnostics v_friend_rows = row_count;
  delete from public.te7_friend_requests
  where (sender_id=v_user and receiver_id=p_friend)
     or (sender_id=p_friend and receiver_id=v_user);
  get diagnostics v_request_rows = row_count;
  return (v_friend_rows + v_request_rows) > 0;
end;
$function$;

create or replace function public.te7_block_player(p_player uuid)
returns boolean language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare v_user uuid := auth.uid();
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  if p_player is null or p_player=v_user then raise exception 'Invalid player'; end if;
  perform pg_advisory_xact_lock(hashtextextended(least(v_user,p_player)::text || ':' ||
    greatest(v_user,p_player)::text,0));
  insert into public.te7_blocks(blocker_id,blocked_id)
  values(v_user,p_player) on conflict do nothing;
  delete from public.te7_friendships
  where user_low=least(v_user,p_player) and user_high=greatest(v_user,p_player);
  delete from public.te7_friend_requests
  where (sender_id=v_user and receiver_id=p_player)
     or (sender_id=p_player and receiver_id=v_user);
  delete from public.te7_room_invites
  where (sender_id=v_user and receiver_id=p_player)
     or (sender_id=p_player and receiver_id=v_user);
  return true;
end;
$function$;

create or replace function public.te7_unblock_player(p_player uuid)
returns boolean language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
begin
  if auth.uid() is null then raise exception 'Sign in required'; end if;
  if p_player is null or p_player=auth.uid() then raise exception 'Invalid player'; end if;
  delete from public.te7_blocks where blocker_id=auth.uid() and blocked_id=p_player;
  return found;
end;
$function$;

create or replace function public.te7_report_player(
  p_player uuid, p_category text, p_details text default ''
)
returns uuid language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare v_user uuid := auth.uid(); v_id uuid; v_count integer;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  if p_player is null or p_player=v_user then raise exception 'Invalid player'; end if;
  if p_category is null or p_category not in
    ('harassment','cheating','spam','inappropriate_name','other') then
    raise exception 'Invalid report category';
  end if;
  if char_length(coalesce(p_details,'')) > 500 then raise exception 'Report is too long'; end if;
  perform pg_advisory_xact_lock(hashtextextended(v_user::text || ':te7-report',0));
  select count(*) into v_count from public.te7_player_reports
  where reporter_id=v_user and created_at > now() - interval '10 minutes';
  if v_count >= 5 then raise exception 'Report rate limit reached; try again later'; end if;
  insert into public.te7_player_reports(reporter_id,reported_id,category,details)
  values(v_user,p_player,p_category,coalesce(p_details,''))
  returning id into v_id;
  return v_id;
end;
$function$;

create or replace function public.te7_send_room_invite(p_room uuid,p_friend uuid)
returns uuid language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare
  v_user uuid := auth.uid(); v_room public.te7_rooms%rowtype;
  v_count integer; v_invite uuid;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  if p_friend is null or p_friend=v_user then raise exception 'Invalid player'; end if;
  perform pg_advisory_xact_lock(hashtextextended(least(v_user,p_friend)::text || ':' ||
    greatest(v_user,p_friend)::text,0));
  select * into v_room from public.te7_rooms where id=p_room for update;
  if not found or v_room.status<>'waiting'
     or (v_room.expires_at is not null and v_room.expires_at <= now()) then
    raise exception 'Room is closed or expired';
  end if;
  if not exists(select 1 from public.te7_room_members
                where room_id=p_room and user_id=v_user) then
    raise exception 'Join a room first';
  end if;
  if not exists(select 1 from public.te7_friendships f
    where f.user_low=least(v_user,p_friend) and f.user_high=greatest(v_user,p_friend)) then
    raise exception 'You can invite friends only';
  end if;
  if exists(select 1 from public.te7_blocks b
    where (b.blocker_id=v_user and b.blocked_id=p_friend)
       or (b.blocker_id=p_friend and b.blocked_id=v_user)) then
    raise exception 'Room invitation unavailable because one player is blocked';
  end if;
  select count(*) into v_count from public.te7_room_members where room_id=p_room;
  if v_count >= v_room.max_players then raise exception 'Room is full'; end if;
  select id into v_invite from public.te7_room_invites
  where room_id=p_room and receiver_id=p_friend and status='pending'
  for update;
  if found then return v_invite; end if;
  insert into public.te7_room_invites(room_id,sender_id,receiver_id)
  values(p_room,v_user,p_friend) returning id into v_invite;
  return v_invite;
end;
$function$;


create or replace function public.te7_accept_room_invite(p_invite uuid,p_role text default 'runner')
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare
  v_user uuid := auth.uid(); v_sender uuid; v_inv public.te7_room_invites%rowtype;
  v_room public.te7_rooms%rowtype; v_count integer;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  if p_role is null or p_role not in ('runner','hunter') then raise exception 'Invalid role'; end if;
  perform pg_advisory_xact_lock(hashtextextended(v_user::text || ':te7-room-membership',0));
  select sender_id into v_sender from public.te7_room_invites
    where id=p_invite and receiver_id=v_user and status='pending';
  if not found then raise exception 'Invite unavailable'; end if;
  perform pg_advisory_xact_lock(hashtextextended(least(v_user,v_sender)::text || ':' ||
    greatest(v_user,v_sender)::text,0));
  select * into v_inv from public.te7_room_invites
    where id=p_invite and receiver_id=v_user and status='pending' for update;
  if not found then raise exception 'Invite unavailable'; end if;
  select * into v_room from public.te7_rooms where id=v_inv.room_id for update;
  if not found or v_room.status<>'waiting'
     or (v_room.expires_at is not null and v_room.expires_at<=now()) then
    raise exception 'Room is closed or expired';
  end if;
  if exists(select 1 from public.te7_blocks b
    where (b.blocker_id=v_user and b.blocked_id=v_inv.sender_id)
       or (b.blocker_id=v_inv.sender_id and b.blocked_id=v_user)) then
    raise exception 'Room invitation unavailable because one player is blocked';
  end if;
  if exists(select 1 from public.te7_room_members rm
            join public.te7_rooms other_room on other_room.id=rm.room_id
            where rm.user_id=v_user and rm.room_id<>v_room.id
              and (other_room.status='playing' or (other_room.status='waiting' and
                (other_room.expires_at is null or other_room.expires_at>now())))) then
    raise exception 'Leave your current room before joining another';
  end if;
  if exists(select 1 from public.te7_room_members
            where room_id=v_room.id and user_id=v_user) then
    update public.te7_room_invites set status='accepted' where id=p_invite;
    return jsonb_build_object('room_id',v_room.id,'room_code',v_room.room_code,
      'mode',v_room.mode,'already_joined',true);
  end if;
  select count(*) into v_count from public.te7_room_members where room_id=v_room.id;
  if v_count>=v_room.max_players then raise exception 'Room is full'; end if;
  insert into public.te7_room_members(room_id,user_id,player_role)
    values(v_room.id,v_user,p_role);
  update public.te7_room_invites set status='accepted' where id=p_invite;
  return jsonb_build_object('room_id',v_room.id,'room_code',v_room.room_code,
    'mode',v_room.mode,'already_joined',false);
end;
$function$;


create or replace function public.te7_decline_room_invite(p_invite uuid)
returns boolean language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
begin
  if auth.uid() is null then raise exception 'Sign in required'; end if;
  update public.te7_room_invites set status='declined'
  where id=p_invite and receiver_id=auth.uid() and status='pending';
  return found;
end;
$function$;

create or replace function public.te7_join_room(p_code text,p_role text default 'runner')
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare v_user uuid := auth.uid(); v_room public.te7_rooms%rowtype; v_count integer;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  if p_role is null or p_role not in ('runner','hunter') then raise exception 'Invalid role'; end if;
  if p_code is null or char_length(trim(p_code))<>6 then raise exception 'Invalid room code'; end if;
  perform pg_advisory_xact_lock(hashtextextended(v_user::text || ':te7-room-membership',0));
  select * into v_room from public.te7_rooms
  where room_code=upper(trim(p_code)) for update;
  if not found or v_room.status<>'waiting'
     or (v_room.expires_at is not null and v_room.expires_at <= now()) then
    raise exception 'Room not found, closed or expired';
  end if;
  if exists(select 1 from public.te7_room_members rm
    join public.te7_blocks b on
      (b.blocker_id=v_user and b.blocked_id=rm.user_id)
      or (b.blocker_id=rm.user_id and b.blocked_id=v_user)
    where rm.room_id=v_room.id) then
    raise exception 'Room unavailable because a player is blocked';
  end if;
  if exists(select 1 from public.te7_room_members rm
            join public.te7_rooms other_room on other_room.id=rm.room_id
            where rm.user_id=v_user and rm.room_id<>v_room.id
              and (other_room.status='playing' or (other_room.status='waiting' and
                (other_room.expires_at is null or other_room.expires_at>now())))) then
    raise exception 'Leave your current room before joining another';
  end if;
  if exists(select 1 from public.te7_room_members
            where room_id=v_room.id and user_id=v_user) then
    return jsonb_build_object('room_id',v_room.id,'room_code',v_room.room_code,
      'mode',v_room.mode,'already_joined',true);
  end if;
  select count(*) into v_count from public.te7_room_members where room_id=v_room.id;
  if v_count>=v_room.max_players then raise exception 'Room is full'; end if;
  insert into public.te7_room_members(room_id,user_id,player_role)
  values(v_room.id,v_user,p_role);
  return jsonb_build_object('room_id',v_room.id,'room_code',v_room.room_code,
    'mode',v_room.mode,'already_joined',false);
end;
$function$;

create or replace function public.te7_start_room(p_room uuid)
returns boolean language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare v_user uuid := auth.uid(); v_host uuid; v_status text; v_expires timestamptz;
        v_count integer; v_ready integer; v_runner integer; v_hunter integer;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  select host_id,status,expires_at into v_host,v_status,v_expires
  from public.te7_rooms where id=p_room for update;
  if not found or v_host is distinct from v_user then raise exception 'Only room host can start'; end if;
  if v_status<>'waiting' then raise exception 'Room is not waiting'; end if;
  if v_expires is not null and v_expires<=now() then raise exception 'Room expired'; end if;
  select count(*),count(*) filter(where is_ready),
         count(*) filter(where player_role='runner'),
         count(*) filter(where player_role='hunter')
  into v_count,v_ready,v_runner,v_hunter
  from public.te7_room_members where room_id=p_room;
  if v_count<2 then raise exception 'At least two players required'; end if;
  if v_count>8 then raise exception 'Room capacity exceeded'; end if;
  if v_ready<>v_count then raise exception 'Everyone must be ready'; end if;
  if v_runner<1 or v_hunter<1 then raise exception 'Choose at least one Runner and one Hunter'; end if;
  update public.te7_rooms set status='playing' where id=p_room;
  update public.te7_game_state set
    state=jsonb_build_object('phase','playing','started_at',now(),'duration',90),
    revision=revision+1,updated_by=v_user,updated_at=now()
  where room_id=p_room;
  return true;
end;
$function$;

create or replace function public.te7_leave_room(p_room uuid)
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare
  v_user uuid := auth.uid(); v_host uuid; v_status text; v_next_host uuid;
  v_remaining integer; v_runner integer; v_hunter integer; v_continues boolean := false;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  perform pg_advisory_xact_lock(hashtextextended(v_user::text || ':te7-room-membership',0));
  select host_id,status into v_host,v_status
  from public.te7_rooms where id=p_room for update;
  if not found then return jsonb_build_object('left',false,'reason','room_not_found'); end if;
  delete from public.te7_room_members where room_id=p_room and user_id=v_user;
  if not found then return jsonb_build_object('left',false,'reason','not_a_member'); end if;
  delete from public.te7_player_states where room_id=p_room and user_id=v_user;
  delete from public.te7_room_invites
  where room_id=p_room and (sender_id=v_user or receiver_id=v_user);
  select count(*) into v_remaining from public.te7_room_members where room_id=p_room;
  if v_remaining=0 then
    update public.te7_rooms set status='closed' where id=p_room;
    delete from public.te7_game_state where room_id=p_room;
    return jsonb_build_object('left',true,'closed',true,'match_continues',false);
  end if;
  if v_host=v_user then
    select user_id into v_next_host from public.te7_room_members
    where room_id=p_room order by joined_at,user_id limit 1;
    update public.te7_rooms set host_id=v_next_host where id=p_room;
  end if;
  if v_status='playing' then
    select count(*) filter(where player_role='runner'),
           count(*) filter(where player_role='hunter')
    into v_runner,v_hunter from public.te7_room_members where room_id=p_room;
    if v_runner=0 or v_hunter=0 then
      update public.te7_game_state set
        state=jsonb_build_object('phase','finished','result','Player left the match',
          'reason','player_left','finished_at',now()),
        revision=revision+1,updated_by=null,updated_at=now()
      where room_id=p_room;
      update public.te7_room_members
      set player_role=case when player_role='runner' then 'hunter' else 'runner' end,
          is_ready=false where room_id=p_room;
      update public.te7_rooms set status='waiting',
        expires_at=now()+interval '30 minutes' where id=p_room;
    else
      v_continues := true;
    end if;
  end if;
  return jsonb_build_object('left',true,'closed',false,'new_host',v_next_host,
    'match_continues',v_continues);
end;
$function$;

-- Keep the room-expiry timestamp populated for pre-existing TE7 rooms.
update public.te7_rooms set expires_at = created_at + interval '30 minutes'
where expires_at is null;

-- A database scheduler now runs cleanup every five minutes. The command is a
-- single TE7-only UPDATE; no HTTP secret or PAHU function is involved.
do $te7_cron$
declare v_job bigint;
begin
  if to_regclass('cron.job') is null then
    raise exception 'pg_cron is required for reliable TE7 room expiry';
  end if;
  for v_job in select jobid from cron.job where jobname='te7-expire-waiting-rooms' loop
    perform cron.unschedule(v_job);
  end loop;
    perform cron.schedule(
      'te7-expire-waiting-rooms',
      '*/5 * * * *',
      'update public.te7_rooms set status = ''closed'' where status = ''waiting'' and expires_at is not null and expires_at < now()'
    );
end;
$te7_cron$;

-- Explicit least-privilege EXECUTE grants for every Phase 2 RPC.
revoke execute on function public.te7_send_friend_request(uuid) from public, anon;
revoke execute on function public.te7_decline_room_invite(uuid) from public, anon;
grant execute on function public.te7_send_friend_request(uuid) to authenticated;
grant execute on function public.te7_decline_room_invite(uuid) to authenticated;
grant execute on function public.te7_cancel_friend_request(uuid) to authenticated;
grant execute on function public.te7_remove_friend(uuid) to authenticated;
grant execute on function public.te7_block_player(uuid) to authenticated;
grant execute on function public.te7_unblock_player(uuid) to authenticated;
grant execute on function public.te7_report_player(uuid,text,text) to authenticated;
grant execute on function public.te7_leave_room(uuid) to authenticated;
grant execute on function public.te7_accept_friend_request(uuid) to authenticated;
grant execute on function public.te7_decline_friend_request(uuid) to authenticated;
grant execute on function public.te7_send_room_invite(uuid,uuid) to authenticated;
grant execute on function public.te7_accept_room_invite(uuid,text) to authenticated;
grant execute on function public.te7_decline_room_invite(uuid) to authenticated;
grant execute on function public.te7_join_room(text,text) to authenticated;
grant execute on function public.te7_start_room(uuid) to authenticated;
revoke execute on function public.te7_expire_waiting_rooms() from public, anon, authenticated;
grant execute on function public.te7_expire_waiting_rooms() to service_role;



-- Recover the signed-in player's most recent active room after an app reload.
create or replace function public.te7_reconnect_room()
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare v_user uuid := auth.uid(); v_result jsonb;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  select jsonb_build_object(
    'room_id',r.id,'room_code',r.room_code,'mode',r.mode,
    'status',r.status,'host_id',r.host_id,'max_players',r.max_players,
    'expires_at',r.expires_at,'player_role',m.player_role,'is_ready',m.is_ready
  ) into v_result
  from public.te7_room_members m
  join public.te7_rooms r on r.id=m.room_id
  where m.user_id=v_user and r.status in ('waiting','playing')
    and (r.status='playing' or r.expires_at is null or r.expires_at>now())
  order by m.joined_at desc
  limit 1;
  return v_result;
end;
$function$;
revoke execute on function public.te7_reconnect_room() from public, anon;
grant execute on function public.te7_reconnect_room() to authenticated;



create or replace function public.te7_create_room(p_mode text,p_role text default 'runner')
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare v_user uuid := auth.uid(); v_id uuid; v_code text; v_max integer;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  perform pg_advisory_xact_lock(hashtextextended(v_user::text || ':te7-room-membership',0));
  if exists(select 1 from public.te7_room_members rm
            join public.te7_rooms r on r.id=rm.room_id
            where rm.user_id=v_user and (r.status='playing' or (r.status='waiting' and (r.expires_at is null or r.expires_at>now())))) then
    raise exception 'Leave your current room before creating another';
  end if;
  if p_mode is null or p_mode not in ('duo','squad') then raise exception 'Invalid mode'; end if;
  if p_role is null or p_role not in ('runner','hunter') then raise exception 'Invalid role'; end if;
  v_max := case when p_mode='duo' then 2 else 8 end;
  loop
    v_code := upper(substr(encode(gen_random_bytes(5),'hex'),1,6));
    exit when not exists(select 1 from public.te7_rooms where room_code=v_code);
  end loop;
  insert into public.te7_rooms(room_code,host_id,mode,max_players)
    values(v_code,v_user,p_mode,v_max) returning id into v_id;
  insert into public.te7_room_members(room_id,user_id,player_role)
    values(v_id,v_user,p_role);
  insert into public.te7_game_state(room_id,state)
    values(v_id,jsonb_build_object('phase','lobby','players',jsonb_build_array()));
  return jsonb_build_object('room_id',v_id,'room_code',v_code,
    'mode',p_mode,'max_players',v_max);
end;
$function$;


-- Explicit per-team score and round-statistics container for duo/squad modes.
create table if not exists public.te7_room_team_scores (
  room_id uuid not null references public.te7_rooms(id) on delete cascade,
  team_key text not null check (char_length(team_key) between 1 and 32),
  score integer not null default 0 check (score >= 0),
  stats jsonb not null default '{}'::jsonb
    check (jsonb_typeof(stats) = 'object'),
  updated_at timestamptz not null default now(),
  primary key (room_id,team_key)
);
alter table public.te7_room_team_scores enable row level security;
drop policy if exists te7_team_scores_read_room_members on public.te7_room_team_scores;
create policy te7_team_scores_read_room_members on public.te7_room_team_scores
  for select to authenticated using (
    exists (select 1 from public.te7_room_members rm
            where rm.room_id = public.te7_room_team_scores.room_id
              and rm.user_id = (select auth.uid()))
  );
revoke all on public.te7_room_team_scores from public, anon, authenticated;
grant select on public.te7_room_team_scores to authenticated;


create or replace function public.te7_server_finish_round(p_room uuid,p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare
  v_state jsonb;
  v_room_status text;
  v_result text;
begin
  if coalesce(auth.role(),'') <> 'service_role' then
    raise exception 'Service role required';
  end if;
  if p_reason is null or p_reason not in ('capture','timeout') then
    raise exception 'Invalid finish reason';
  end if;
  select status into v_room_status
    from public.te7_rooms where id=p_room for update;
  if not found or v_room_status<>'playing' then
    return jsonb_build_object('finished',false);
  end if;
  select state into v_state
    from public.te7_game_state where room_id=p_room for update;
  if not found or v_state->>'phase'<>'playing' then
    return jsonb_build_object('finished',false);
  end if;
  v_result := case
    when p_reason='capture' then 'Hunter caught Runner'
    else 'Runner survived the round'
  end;
  update public.te7_game_state
  set state=jsonb_build_object('phase','finished','result',v_result,
        'finished_at',now(),'reason',p_reason),
      revision=revision+1,updated_by=null,updated_at=now()
  where room_id=p_room;
  update public.te7_room_members
  set player_role=case when player_role='runner' then 'hunter' else 'runner' end,
      is_ready=false
  where room_id=p_room;
  update public.te7_rooms
  set status='waiting',expires_at=now()+interval '30 minutes'
  where id=p_room;
  return jsonb_build_object('finished',true,'result',v_result);
end;
$function$;
revoke execute on function public.te7_server_finish_round(uuid,text) from public, anon, authenticated;
grant execute on function public.te7_server_finish_round(uuid,text) to service_role;



-- Make the caller contract explicit for the pre-existing TE7 room/social RPCs too.
-- CREATE OR REPLACE preserves ACLs, but this migration must not rely on that history.
revoke execute on function public.te7_accept_friend_request(uuid) from public, anon;
revoke execute on function public.te7_decline_friend_request(uuid) from public, anon;
revoke execute on function public.te7_send_room_invite(uuid,uuid) from public, anon;
revoke execute on function public.te7_accept_room_invite(uuid,text) from public, anon;
revoke execute on function public.te7_join_room(text,text) from public, anon;
revoke execute on function public.te7_create_room(text,text) from public, anon;
revoke execute on function public.te7_start_room(uuid) from public, anon;

grant execute on function public.te7_accept_friend_request(uuid) to authenticated;
grant execute on function public.te7_decline_friend_request(uuid) to authenticated;
grant execute on function public.te7_send_room_invite(uuid,uuid) to authenticated;
grant execute on function public.te7_accept_room_invite(uuid,text) to authenticated;
grant execute on function public.te7_join_room(text,text) to authenticated;
grant execute on function public.te7_create_room(text,text) to authenticated;
grant execute on function public.te7_start_room(uuid) to authenticated;

