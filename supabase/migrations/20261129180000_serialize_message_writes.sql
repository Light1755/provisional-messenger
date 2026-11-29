-- Serialize message writes per conversation before enforcing row and byte caps.
-- This prevents two concurrent requests from both observing available capacity
-- and exceeding the 5,000-message / 100 MiB per-chat limits.

create or replace function public.send_text_message(
  p_conversation_id uuid,
  p_client_id uuid,
  p_body text,
  p_reply_to_id uuid default null
)
returns public.messages
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_body text := trim(p_body);
  v_msg public.messages;
  v_count integer;
begin
  if v_uid is null then
    raise exception 'not_authenticated' using errcode = '28000';
  end if;

  if p_client_id is null then
    raise exception 'missing_client_id' using errcode = '22023';
  end if;

  if not public.is_conversation_member(p_conversation_id) then
    raise exception 'conversation_not_found' using errcode = 'P0002';
  end if;

  -- Serialize sends across both participants so per-chat row and byte caps
  -- cannot be exceeded by simultaneous text and attachment requests.
  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_conversation_id::text, 1)
  );

  if v_body is null or length(v_body) = 0 then
    raise exception 'empty_message' using errcode = '22023';
  end if;

  if length(v_body) > 4000 then
    raise exception 'message_too_long' using errcode = '22023';
  end if;

  -- Replies must point at a live message in this same conversation; a
  -- soft-deleted target is a tombstone and cannot be replied to.
  if p_reply_to_id is not null and not exists (
    select 1
    from public.messages
    where id = p_reply_to_id
      and conversation_id = p_conversation_id
      and deleted_at is null
  ) then
    raise exception 'invalid_reply_target' using errcode = '22023';
  end if;

  select * into v_msg
  from public.messages
  where conversation_id = p_conversation_id
    and sender_id = v_uid
    and client_id = p_client_id;

  if found then
    return v_msg;
  end if;

  -- A single conversation must not grow without bound on the free tier.
  select count(*) into v_count
  from public.messages
  where conversation_id = p_conversation_id;
  if v_count >= 5000 then
    raise exception 'conversation_full' using errcode = '22023';
  end if;

  begin
    insert into public.messages (
      conversation_id, sender_id, kind, body, client_id, reply_to_id
    )
    values (
      p_conversation_id, v_uid, 'text', v_body, p_client_id, p_reply_to_id
    )
    returning * into v_msg;
  exception
    when unique_violation then
      select * into v_msg
      from public.messages
      where conversation_id = p_conversation_id
        and sender_id = v_uid
        and client_id = p_client_id;
      if not found then
        raise;
      end if;
      return v_msg;
  end;

  update public.conversations
  set updated_at = now()
  where id = p_conversation_id;

  return v_msg;
end;
$$;

create or replace function public.send_attachment_message(
  p_conversation_id uuid,
  p_client_id uuid,
  p_kind text,
  p_file_name text,
  p_mime text,
  p_duration_ms integer,
  p_data_base64 text,
  p_reply_to_id uuid default null
)
returns public.messages
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_kind text := lower(trim(p_kind));
  v_name text := nullif(trim(p_file_name), '');
  v_mime text := nullif(trim(p_mime), '');
  v_data bytea;
  v_size integer;
  v_msg public.messages;
  v_count integer;
  v_bytes bigint;
begin
  if v_uid is null then
    raise exception 'not_authenticated' using errcode = '28000';
  end if;

  if p_client_id is null then
    raise exception 'missing_client_id' using errcode = '22023';
  end if;

  if not public.is_conversation_member(p_conversation_id) then
    raise exception 'conversation_not_found' using errcode = 'P0002';
  end if;

  -- Serialize sends across both participants so per-chat row and byte caps
  -- cannot be exceeded by simultaneous text and attachment requests.
  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_conversation_id::text, 1)
  );

  -- Replies must point at a live message in this same conversation.
  if p_reply_to_id is not null and not exists (
    select 1
    from public.messages
    where id = p_reply_to_id
      and conversation_id = p_conversation_id
      and deleted_at is null
  ) then
    raise exception 'invalid_reply_target' using errcode = '22023';
  end if;

  if v_kind is null or v_kind not in ('file', 'voice') then
    raise exception 'invalid_kind' using errcode = '22023';
  end if;

  if v_name is null or v_mime is null or p_data_base64 is null then
    raise exception 'missing_attachment' using errcode = '22023';
  end if;

  if length(v_name) > 200 then
    raise exception 'file_name_too_long' using errcode = '22023';
  end if;

  if length(v_mime) > 200 then
    raise exception 'mime_too_long' using errcode = '22023';
  end if;

  if v_kind = 'file' and p_duration_ms is not null then
    raise exception 'invalid_kind' using errcode = '22023';
  end if;

  if v_kind = 'voice' and (
    p_duration_ms is null or p_duration_ms < 500 or p_duration_ms > 600000
  ) then
    raise exception 'invalid_voice_duration' using errcode = '22023';
  end if;

  if v_kind = 'voice' and v_mime not like 'audio/%' then
    raise exception 'invalid_voice_mime' using errcode = '22023';
  end if;

  -- Reject oversized payloads before decoding. 5 MiB needs at most 7,069,056
  -- base64 characters (ceil(bytes / 3) * 4). Without this guard a caller could
  -- make the database allocate tens of megabytes before the byte-size check.
  if length(p_data_base64) > 7069056 then
    raise exception 'attachment_too_large' using errcode = '22023';
  end if;

  begin
    v_data := decode(p_data_base64, 'base64');
  exception
    when others then
      raise exception 'invalid_attachment' using errcode = '22023';
  end;

  v_size := octet_length(v_data);
  if v_size < 1 or v_size > 5242880 then
    raise exception 'attachment_too_large' using errcode = '22023';
  end if;

  select * into v_msg
  from public.messages
  where conversation_id = p_conversation_id
    and sender_id = v_uid
    and client_id = p_client_id;

  if found then
    return v_msg;
  end if;

  -- Bound both the row count and stored payload bytes. The per-file limit is
  -- still 5 MiB; this cap stops one long-lived chat from exhausting the project.
  select count(*) into v_count
  from public.messages
  where conversation_id = p_conversation_id;
  if v_count >= 5000 then
    raise exception 'conversation_full' using errcode = '22023';
  end if;

  select coalesce(sum(attachment_size), 0) into v_bytes
  from public.messages
  where conversation_id = p_conversation_id;
  if v_bytes + v_size > 104857600 then
    raise exception 'conversation_storage_full' using errcode = '22023';
  end if;

  begin
    insert into public.messages (
      conversation_id, sender_id, kind, attachment_name, attachment_mime,
      attachment_size, duration_ms, client_id, reply_to_id
    )
    values (
      p_conversation_id, v_uid, v_kind, v_name, v_mime,
      v_size, p_duration_ms, p_client_id, p_reply_to_id
    )
    returning * into v_msg;

    insert into public.message_attachments (message_id, data)
    values (v_msg.id, v_data);
  exception
    when unique_violation then
      select * into v_msg
      from public.messages
      where conversation_id = p_conversation_id
        and sender_id = v_uid
        and client_id = p_client_id;
      if not found then
        raise;
      end if;
      return v_msg;
  end;

  update public.conversations
  set updated_at = now()
  where id = p_conversation_id;

  return v_msg;
end;
$$;

notify pgrst, 'reload schema';
