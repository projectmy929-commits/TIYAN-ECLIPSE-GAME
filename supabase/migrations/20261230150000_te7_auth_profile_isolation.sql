-- TIYAN-ECLIPSE-only Auth profile bootstrap isolation.
-- auth.users is shared by applications using this Supabase project.
-- Keep the TE7 trigger, but do not create TE7 profiles for unrelated signups.

create or replace function public.te7_handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public, pg_temp
as $function$
begin
  if coalesce(new.raw_user_meta_data ->> 'app_id', '') <> 'tiyan-eclipse' then
    return new;
  end if;

  insert into public.te7_profiles(user_id, display_name)
  values (
    new.id,
    coalesce(
      nullif(left(trim(coalesce(new.raw_user_meta_data ->> 'display_name', '')), 24), ''),
      'Player'
    )
  )
  on conflict (user_id) do nothing;

  return new;
end;
$function$;

-- A user who already has an Auth account may intentionally sign into TIYAN.
-- Create only that user's TIYAN profile, using the authenticated identity.
create or replace function public.te7_ensure_profile(p_display_name text default 'Player')
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $function$
declare
  v_user uuid := auth.uid();
  v_name text;
  v_profile jsonb;
begin
  if v_user is null then
    raise exception 'Sign in required';
  end if;

  v_name := coalesce(
    nullif(left(trim(coalesce(p_display_name, '')), 24), ''),
    'Player'
  );

  insert into public.te7_profiles(user_id, display_name)
  values (v_user, v_name)
  on conflict (user_id) do nothing;

  select jsonb_build_object(
    'user_id', user_id,
    'player_uid', player_uid,
    'display_name', display_name,
    'created_at', created_at,
    'last_seen_at', last_seen_at
  )
  into v_profile
  from public.te7_profiles
  where user_id = v_user;

  if v_profile is null then
    raise exception 'Could not create TIYAN profile';
  end if;

  return v_profile;
end;
$function$;

-- Trigger execution remains intact; the function is not an RPC for API roles.
revoke execute on function public.te7_handle_new_user() from public, anon, authenticated;
revoke execute on function public.te7_ensure_profile(text) from public, anon, authenticated;
grant execute on function public.te7_ensure_profile(text) to authenticated;
