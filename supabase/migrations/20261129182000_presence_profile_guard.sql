-- Do not allow a stale anonymous session to recreate presence after
-- the inactivity job has released its profile and conversations.

-- Existing profiles created before presence tracking may have no row.
-- Seed a fresh last-seen timestamp once so the first cleanup pass does not
-- mistake missing historical data for 48 hours of inactivity.
insert into public.user_presence (user_id, last_seen)
select p.id, now()
from public.profiles p
left join public.user_presence up on up.user_id = p.id
where up.user_id is null
on conflict (user_id) do nothing;

create or replace function public.touch_presence()
returns timestamptz
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_now timestamptz;
begin
  if v_uid is null then
    raise exception 'not_authenticated' using errcode = '28000';
  end if;

  if not exists (select 1 from public.profiles where id = v_uid) then
    raise exception 'profile_not_found' using errcode = 'P0002';
  end if;

  insert into public.user_presence (user_id, last_seen)
  values (v_uid, now())
  on conflict (user_id) do update set last_seen = excluded.last_seen
  returning last_seen into v_now;

  return v_now;
end;
$$;

notify pgrst, 'reload schema';

-- Profile deletion (manual burn or inactivity expiry) also removes the
-- associated last-seen row. The auth user may remain after inactivity, so the
-- user_presence foreign key alone would not clean this metadata up.
create or replace function public.handle_profile_delete()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  delete from public.conversations
  where id in (
    select conversation_id
    from public.conversation_members
    where user_id = old.id
  );

  delete from public.user_presence where user_id = old.id;

  return old;
end;
$$;
