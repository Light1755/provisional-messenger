-- Do not allow a stale anonymous session to recreate presence after
-- the inactivity job has released its profile and conversations.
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
