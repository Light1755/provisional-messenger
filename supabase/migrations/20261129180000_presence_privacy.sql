-- Restrict presence metadata to the conversation-scoped RPC.
--
-- The app reads a partner's presence only through get_partner_presence(), a
-- SECURITY DEFINER function that first verifies the caller belongs to the live
-- conversation. Direct SELECT access would allow authenticated users to
-- enumerate every anonymous auth user id and last-seen timestamp.

drop policy if exists user_presence_select on public.user_presence;
revoke select on public.user_presence from anon, authenticated;

notify pgrst, 'reload schema';
