-- TIYAN-ECLIPSE Phase 2 follow-up: serialize room entry with block changes.
-- A room invite acceptance must check every current member, not only its sender.
-- Room-code joins and invite acceptance take the same canonical pair locks used
-- by te7_block_player before locking the room row, then re-check the member set.

create or replace function public.te7_accept_room_invite(
  p_invite uuid,
  p_role text default 'runner'
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare
  v_user uuid := auth.uid();
  v_sender uuid;
  v_room_id uuid;
  v_inv public.te7_room_invites%rowtype;
  v_room public.te7_rooms%rowtype;
  v_count integer;
  v_member_ids uuid[];
  v_current_member_ids uuid[];
  v_lock_ids uuid[];
  v_lock_id uuid;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  if p_role is null or p_role not in ('runner','hunter') then
    raise exception 'Invalid role';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended(v_user::text || ':te7-room-membership',0)
  );

  select sender_id,room_id into v_sender,v_room_id
  from public.te7_room_invites
  where id=p_invite and receiver_id=v_user and status='pending';
  if not found then raise exception 'Invite unavailable'; end if;

  select array_agg(user_id order by user_id) into v_member_ids
  from public.te7_room_members
  where room_id=v_room_id;

  select array_agg(member_id order by member_id) into v_lock_ids
  from (
    select distinct member_id
    from (
      select unnest(coalesce(v_member_ids,array[]::uuid[])) as member_id
      union all
      select v_sender
    ) lock_members
    where member_id <> v_user
  ) ordered_members;

  for v_lock_id in
    select unnest(coalesce(v_lock_ids,array[]::uuid[]))
  loop
    perform pg_advisory_xact_lock(
      hashtextextended(
        least(v_user,v_lock_id)::text || ':' ||
        greatest(v_user,v_lock_id)::text,
        0
      )
    );
  end loop;

  select * into v_inv
  from public.te7_room_invites
  where id=p_invite and receiver_id=v_user and status='pending'
  for update;
  if not found or v_inv.room_id is distinct from v_room_id
     or v_inv.sender_id is distinct from v_sender then
    raise exception 'Invite unavailable';
  end if;

  select * into v_room
  from public.te7_rooms
  where id=v_room_id
  for update;
  if not found or v_room.status<>'waiting'
     or (v_room.expires_at is not null and v_room.expires_at<=now()) then
    raise exception 'Room is closed or expired';
  end if;

  select array_agg(user_id order by user_id) into v_current_member_ids
  from public.te7_room_members
  where room_id=v_room.id;

  if coalesce(v_member_ids,array[]::uuid[])
     is distinct from coalesce(v_current_member_ids,array[]::uuid[]) then
    raise exception 'Room membership changed; retry the invitation';
  end if;

  if not exists (
    select 1 from public.te7_room_members
    where room_id=v_room.id and user_id=v_sender
  ) then
    raise exception 'Invite sender is no longer in the room';
  end if;

  if exists (
    select 1
    from public.te7_room_members rm
    join public.te7_blocks b
      on (b.blocker_id=v_user and b.blocked_id=rm.user_id)
      or (b.blocker_id=rm.user_id and b.blocked_id=v_user)
    where rm.room_id=v_room.id
  ) then
    raise exception 'Room unavailable because a player is blocked';
  end if;

  if exists (
    select 1
    from public.te7_room_members rm
    join public.te7_rooms other_room on other_room.id=rm.room_id
    where rm.user_id=v_user and rm.room_id<>v_room.id
      and (
        other_room.status='playing'
        or (
          other_room.status='waiting'
          and (other_room.expires_at is null or other_room.expires_at>now())
        )
      )
  ) then
    raise exception 'Leave your current room before joining another';
  end if;

  if exists (
    select 1 from public.te7_room_members
    where room_id=v_room.id and user_id=v_user
  ) then
    update public.te7_room_invites set status='accepted' where id=p_invite;
    return jsonb_build_object(
      'room_id',v_room.id,'room_code',v_room.room_code,
      'mode',v_room.mode,'already_joined',true
    );
  end if;

  select count(*) into v_count
  from public.te7_room_members where room_id=v_room.id;
  if v_count>=v_room.max_players then raise exception 'Room is full'; end if;

  insert into public.te7_room_members(room_id,user_id,player_role)
  values(v_room.id,v_user,p_role);
  update public.te7_room_invites set status='accepted' where id=p_invite;

  return jsonb_build_object(
    'room_id',v_room.id,'room_code',v_room.room_code,
    'mode',v_room.mode,'already_joined',false
  );
end;
$function$;

create or replace function public.te7_join_room(
  p_code text,
  p_role text default 'runner'
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, auth, private, extensions, pg_temp
as $function$
declare
  v_user uuid := auth.uid();
  v_room_id uuid;
  v_room public.te7_rooms%rowtype;
  v_count integer;
  v_member_ids uuid[];
  v_current_member_ids uuid[];
  v_lock_ids uuid[];
  v_lock_id uuid;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  if p_role is null or p_role not in ('runner','hunter') then
    raise exception 'Invalid role';
  end if;
  if p_code is null or char_length(trim(p_code))<>6 then
    raise exception 'Invalid room code';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended(v_user::text || ':te7-room-membership',0)
  );

  select id into v_room_id
  from public.te7_rooms
  where room_code=upper(trim(p_code));
  if not found then raise exception 'Room not found, closed or expired'; end if;

  select array_agg(user_id order by user_id) into v_member_ids
  from public.te7_room_members
  where room_id=v_room_id;

  select array_agg(member_id order by member_id) into v_lock_ids
  from (
    select distinct member_id
    from unnest(coalesce(v_member_ids,array[]::uuid[])) as members(member_id)
    where member_id <> v_user
  ) ordered_members;

  for v_lock_id in
    select unnest(coalesce(v_lock_ids,array[]::uuid[]))
  loop
    perform pg_advisory_xact_lock(
      hashtextextended(
        least(v_user,v_lock_id)::text || ':' ||
        greatest(v_user,v_lock_id)::text,
        0
      )
    );
  end loop;

  select * into v_room
  from public.te7_rooms
  where id=v_room_id and room_code=upper(trim(p_code))
  for update;
  if not found or v_room.status<>'waiting'
     or (v_room.expires_at is not null and v_room.expires_at<=now()) then
    raise exception 'Room not found, closed or expired';
  end if;

  select array_agg(user_id order by user_id) into v_current_member_ids
  from public.te7_room_members
  where room_id=v_room.id;

  if coalesce(v_member_ids,array[]::uuid[])
     is distinct from coalesce(v_current_member_ids,array[]::uuid[]) then
    raise exception 'Room membership changed; retry joining';
  end if;

  if exists (
    select 1
    from public.te7_room_members rm
    join public.te7_blocks b
      on (b.blocker_id=v_user and b.blocked_id=rm.user_id)
      or (b.blocker_id=rm.user_id and b.blocked_id=v_user)
    where rm.room_id=v_room.id
  ) then
    raise exception 'Room unavailable because a player is blocked';
  end if;

  if exists (
    select 1
    from public.te7_room_members rm
    join public.te7_rooms other_room on other_room.id=rm.room_id
    where rm.user_id=v_user and rm.room_id<>v_room.id
      and (
        other_room.status='playing'
        or (
          other_room.status='waiting'
          and (other_room.expires_at is null or other_room.expires_at>now())
        )
      )
  ) then
    raise exception 'Leave your current room before joining another';
  end if;

  if exists (
    select 1 from public.te7_room_members
    where room_id=v_room.id and user_id=v_user
  ) then
    return jsonb_build_object(
      'room_id',v_room.id,'room_code',v_room.room_code,
      'mode',v_room.mode,'already_joined',true
    );
  end if;

  select count(*) into v_count
  from public.te7_room_members where room_id=v_room.id;
  if v_count>=v_room.max_players then raise exception 'Room is full'; end if;

  insert into public.te7_room_members(room_id,user_id,player_role)
  values(v_room.id,v_user,p_role);

  return jsonb_build_object(
    'room_id',v_room.id,'room_code',v_room.room_code,
    'mode',v_room.mode,'already_joined',false
  );
end;
$function$;

revoke execute on function public.te7_accept_room_invite(uuid,text) from public, anon;
revoke execute on function public.te7_join_room(text,text) from public, anon;
grant execute on function public.te7_accept_room_invite(uuid,text) to authenticated;
grant execute on function public.te7_join_room(text,text) to authenticated;
