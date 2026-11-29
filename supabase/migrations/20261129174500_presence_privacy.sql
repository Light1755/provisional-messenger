-- Restrict presence reads to the other participant in a shared, active chat.
-- The previous policy exposed every user's last-seen timestamp to every
-- authenticated account. The app only needs partner presence inside a chat.

alter table public.user_presence enable row level security;

drop policy if exists user_presence_select on public.user_presence;
create policy user_presence_select on public.user_presence
for select to authenticated
using (
  exists (
    select 1
    from public.conversation_members mine
    join public.conversation_members partner
      on partner.conversation_id = mine.conversation_id
    join public.conversations c
      on c.id = mine.conversation_id and c.expires_at > now()
    where mine.user_id = auth.uid()
      and partner.user_id = user_presence.user_id
      and partner.user_id <> auth.uid()
  )
);

notify pgrst, 'reload schema';
