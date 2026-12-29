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
