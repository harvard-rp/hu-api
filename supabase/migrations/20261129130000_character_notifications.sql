create schema notification_dispatch;
revoke all on schema notification_dispatch from public, anon, authenticated, service_role;

create table private.character_events (
  id uuid primary key,
  kind text not null check (kind in (
    'character_submitted', 'character_changes_requested', 'character_approved',
    'character_rejected', 'character_archived', 'character_reopening_requested',
    'character_reopening_accepted', 'character_reopening_declined'
  )),
  source_id uuid not null,
  player_id uuid not null references private.players(id) on delete cascade,
  character_id uuid not null,
  house_id uuid check (house_id is null or kind = 'character_approved'),
  created_at timestamptz not null default clock_timestamp(),
  unique (kind, source_id)
);
create index character_events_player on private.character_events (player_id);

create table private.player_notifications (
  event_id uuid primary key references private.character_events(id) on delete cascade,
  recipient_id uuid not null references private.players(id) on delete cascade,
  created_at timestamptz not null default clock_timestamp(),
  read_at timestamptz
);
create index player_notifications_page on private.player_notifications (recipient_id, created_at desc, event_id desc);
create index player_notifications_unread on private.player_notifications (recipient_id) where read_at is null;

create table private.discord_notification_delivery (
  event_id uuid primary key references private.character_events(id) on delete cascade,
  attempts integer not null default 0 check (attempts between 0 and 8),
  available_at timestamptz not null default clock_timestamp(),
  lease_token uuid,
  delivered_at timestamptz,
  failed_at timestamptz,
  last_outcome text check (last_outcome in ('sent', 'retry', 'rate_limited', 'permanent', 'lease_expired')),
  check (delivered_at is null or failed_at is null),
  check (lease_token is null or (delivered_at is null and failed_at is null))
);
create index discord_delivery_ready on private.discord_notification_delivery (available_at, event_id)
  where delivered_at is null and failed_at is null;

alter table private.character_events enable row level security;
alter table private.player_notifications enable row level security;
alter table private.discord_notification_delivery enable row level security;
revoke all on private.character_events, private.player_notifications, private.discord_notification_delivery
  from public, anon, authenticated, service_role;

create role hu_notification_writer nologin noinherit nosuperuser nocreatedb nocreaterole noreplication nobypassrls;
grant hu_notification_writer to postgres with inherit false, set true;
grant usage, create on schema notification_dispatch to hu_notification_writer;
grant usage on schema private to hu_notification_writer;
grant insert on private.character_events, private.player_notifications, private.discord_notification_delivery to hu_notification_writer;
create policy write_event on private.character_events for insert to hu_notification_writer with check (true);
create policy write_notification on private.player_notifications for insert to hu_notification_writer with check (true);
create policy queue_discord on private.discord_notification_delivery for insert to hu_notification_writer with check (true);

set local role hu_notification_writer;
create function notification_dispatch.emit(event_kind text, source_key uuid, recipient uuid, sheet uuid, house uuid default null)
returns void language plpgsql set search_path = '' as $$
declare
  event_key uuid := gen_random_uuid();
begin
  insert into private.character_events (id, kind, source_id, player_id, character_id, house_id)
    values (event_key, event_kind, source_key, recipient, sheet, house)
    on conflict do nothing;
  if found then
    insert into private.player_notifications (event_id, recipient_id) values (event_key, recipient);
    insert into private.discord_notification_delivery (event_id) values (event_key);
  end if;
end;
$$;
revoke all on function notification_dispatch.emit(text, uuid, uuid, uuid, uuid) from public, anon, authenticated, service_role;

create function notification_dispatch.character_changed() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.validation_status = 'submitted' and old.validation_status <> 'submitted' then
    perform notification_dispatch.emit('character_submitted', new.revision, new.player_id, new.id);
  end if;
  if new.current_review_id is not null and new.current_review_id is distinct from old.current_review_id then
    case new.validation_status
      when 'changes_requested' then
        perform notification_dispatch.emit('character_changes_requested', new.current_review_id, new.player_id, new.id);
      when 'approved' then
        perform notification_dispatch.emit('character_approved', new.current_review_id, new.player_id, new.id, new.house_id);
      when 'rejected' then
        perform notification_dispatch.emit('character_rejected', new.current_review_id, new.player_id, new.id);
      else null;
    end case;
    if new.validation_status = 'rejected' and new.archived_at is not null and old.archived_at is null then
      perform notification_dispatch.emit('character_archived', new.current_review_id, new.player_id, new.id);
    end if;
  end if;
  return null;
end;
$$;

create function notification_dispatch.reopening_changed() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    perform notification_dispatch.emit('character_reopening_requested', new.id, new.player_id, new.character_id);
  elsif old.decision is null and new.decision in ('accepted', 'declined') then
    perform notification_dispatch.emit('character_reopening_' || new.decision, new.id, new.player_id, new.character_id);
  end if;
  return null;
end;
$$;
revoke all on function notification_dispatch.character_changed(), notification_dispatch.reopening_changed()
  from public, anon, authenticated, service_role;
grant execute on function notification_dispatch.character_changed(), notification_dispatch.reopening_changed() to postgres;
reset role;
revoke create on schema notification_dispatch from hu_notification_writer;

create trigger character_notification_after_update
  after update of validation_status, current_review_id, archived_at on private.characters
  for each row execute function notification_dispatch.character_changed();
create trigger reopening_notification_after_change
  after insert or update of decision on private.character_reopen_requests
  for each row execute function notification_dispatch.reopening_changed();

grant usage, create on schema notification_dispatch to hu_character_lifecycle;
grant select (id, kind, player_id, character_id, house_id) on private.character_events to hu_character_lifecycle;
grant select, update (read_at) on private.player_notifications to hu_character_lifecycle;
create policy read_owned_events on private.character_events for select to hu_character_lifecycle
  using (player_id in (select p.id from private.players p));
create policy read_owned_notifications on private.player_notifications for select to hu_character_lifecycle
  using (recipient_id in (select p.id from private.players p));
create policy mark_owned_notifications on private.player_notifications for update to hu_character_lifecycle
  using (recipient_id in (select p.id from private.players p))
  with check (recipient_id in (select p.id from private.players p));

set local role hu_character_lifecycle;
create function notification_dispatch.inbox(operation text, page_size integer, before_id uuid, notification_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  caller uuid := character_lifecycle.session_user_id();
  recipient uuid;
  cursor_time timestamptz;
  result jsonb;
  read_time timestamptz;
  limit_rows integer := coalesce(page_size, 20);
begin
  if caller is null then return jsonb_build_object('status', 'unauthenticated'); end if;
  select p.id into recipient from private.players p where p.auth_user_id = caller;
  if not found then return jsonb_build_object('status', 'player_link_required'); end if;

  case operation
    when 'list' then
      if notification_id is not null or limit_rows not between 1 and 50 then
        return jsonb_build_object('status', 'invalid_notification_request');
      end if;
      if before_id is not null then
        select n.created_at into cursor_time from private.player_notifications n
          where n.recipient_id = recipient and n.event_id = before_id;
        if not found then return jsonb_build_object('status', 'invalid_notification_request'); end if;
      end if;
      with page as (
        select n.event_id, n.created_at, n.read_at, e.kind, e.character_id, e.house_id,
          row_number() over (order by n.created_at desc, n.event_id desc) as position
        from private.player_notifications n join private.character_events e on e.id = n.event_id
        where n.recipient_id = recipient and (before_id is null or (n.created_at, n.event_id) < (cursor_time, before_id))
        order by n.created_at desc, n.event_id desc limit limit_rows + 1
      )
      select jsonb_build_object('items', coalesce(jsonb_agg(jsonb_build_object(
        'id', event_id, 'kind', kind, 'characterId', character_id, 'houseId', house_id,
        'createdAt', created_at, 'readAt', read_at
      ) order by position) filter (where position <= limit_rows), '[]'::jsonb),
        'nextCursor', case when count(*) > limit_rows then
          (array_agg(event_id) filter (where position = limit_rows))[1] end)
      into result from page;
    when 'unread_count' then
      if page_size is not null or before_id is not null or notification_id is not null then
        return jsonb_build_object('status', 'invalid_notification_request');
      end if;
      select jsonb_build_object('unreadCount', count(*)) into result
        from private.player_notifications n where n.recipient_id = recipient and n.read_at is null;
    when 'mark_read' then
      if page_size is not null or before_id is not null or notification_id is null then
        return jsonb_build_object('status', 'invalid_notification_request');
      end if;
      update private.player_notifications n set read_at = coalesce(n.read_at, clock_timestamp())
        where n.recipient_id = recipient and n.event_id = notification_id returning n.read_at into read_time;
      if not found then return jsonb_build_object('status', 'notification_not_found'); end if;
      result := jsonb_build_object('id', notification_id, 'readAt', read_time);
    else return jsonb_build_object('status', 'invalid_notification_request');
  end case;
  return jsonb_build_object('status', 'ok', 'data', result);
end;
$$;
revoke all on function notification_dispatch.inbox(text, integer, uuid, uuid) from public, anon, authenticated, service_role;
grant execute on function notification_dispatch.inbox(text, integer, uuid, uuid) to postgres, authenticated;
reset role;
revoke create on schema notification_dispatch from hu_character_lifecycle;

create function public.player_notifications(
  operation text, page_size integer default null, before_id uuid default null, notification_id uuid default null
) returns jsonb language sql volatile security invoker set search_path = ''
begin atomic
  select case when gate.denial is null then
    notification_dispatch.inbox(operation, page_size, before_id, notification_id)
  else jsonb_build_object('status', gate.denial) end
  from recette.admission(case when operation in ('list', 'unread_count') then false
    when operation = 'mark_read' then true end) gate(denial);
end;
revoke all on function public.player_notifications(text, integer, uuid, uuid) from public, anon, authenticated, service_role;
grant execute on function public.player_notifications(text, integer, uuid, uuid) to authenticated;

create role hu_notification_delivery nologin noinherit nosuperuser nocreatedb nocreaterole noreplication nobypassrls;
create role hu_notification_consumer nologin noinherit nosuperuser nocreatedb nocreaterole noreplication nobypassrls;
grant hu_notification_delivery to postgres with inherit false, set true;
grant usage, create on schema notification_dispatch to hu_notification_delivery;
grant usage on schema private, recette to hu_notification_delivery;
grant usage on schema notification_dispatch to hu_notification_consumer;
grant select on private.discord_notification_delivery to hu_notification_delivery;
grant update (attempts, available_at, lease_token, delivered_at, failed_at, last_outcome)
  on private.discord_notification_delivery to hu_notification_delivery;
grant select (id, player_id) on private.character_events to hu_notification_delivery;
grant select (id, discord_id, auth_user_id) on private.players to hu_notification_delivery;
grant select (singleton, mode) on recette.configuration to hu_notification_delivery;
grant select (user_id) on recette.allowed_users to hu_notification_delivery;
create policy read_delivery_queue on private.discord_notification_delivery for select to hu_notification_delivery using (true);
create policy update_delivery_queue on private.discord_notification_delivery for update to hu_notification_delivery
  using (true) with check (true);
create policy deliver_events on private.character_events for select to hu_notification_delivery using (true);
create policy deliver_recette_mode on recette.configuration for select to hu_notification_delivery using (true);
create policy deliver_allowed_users on recette.allowed_users for select to hu_notification_delivery using (true);
create policy deliver_recipient on private.players for select to hu_notification_delivery
  using (exists (select 1 from recette.allowed_users a where a.user_id = auth_user_id));

set local role hu_notification_delivery;
create function notification_dispatch.claim_discord(batch_size integer default 10)
returns table (event_id uuid, discord_id text, lease_token uuid, attempt integer, lease_expires_at timestamptz)
language plpgsql volatile security definer set search_path = '' as $$
declare
  claimed_at timestamptz;
begin
  if batch_size is null or batch_size not between 1 and 25 then
    raise exception 'Discord batch size must be between 1 and 25' using errcode = '22023';
  end if;
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'Discord claims require read committed isolation' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock_shared(982721, 901);
  if not exists (select 1 from recette.configuration where singleton and mode = 'staff') then return; end if;
  claimed_at := clock_timestamp();
  with expired as (
    select q.event_id from private.discord_notification_delivery q
    where q.delivered_at is null and q.failed_at is null and q.attempts = 8 and q.available_at <= claimed_at
    order by q.available_at, q.event_id limit batch_size for update skip locked
  )
  update private.discord_notification_delivery q
    set failed_at = claimed_at, lease_token = null, last_outcome = 'lease_expired'
    from expired where q.event_id = expired.event_id;

  return query
  with ready as (
    select q.event_id, p.discord_id from private.discord_notification_delivery q
    join private.character_events e on e.id = q.event_id
    join private.players p on p.id = e.player_id
    where q.delivered_at is null and q.failed_at is null and q.attempts < 8 and q.available_at <= claimed_at
    order by q.available_at, q.event_id limit batch_size for update of q skip locked
  )
  update private.discord_notification_delivery q
    set attempts = q.attempts + 1, available_at = claimed_at + interval '2 minutes', lease_token = gen_random_uuid()
    from ready where q.event_id = ready.event_id
    returning q.event_id, ready.discord_id, q.lease_token, q.attempts, q.available_at;
end;
$$;

create function notification_dispatch.finish_discord(
  target_event uuid, target_lease uuid, outcome text, retry_after_seconds integer default null
) returns boolean language plpgsql volatile security definer set search_path = '' as $$
declare
  finished_at timestamptz;
begin
  if target_event is null or target_lease is null or outcome is null
    or outcome not in ('sent', 'retry', 'rate_limited', 'permanent')
    or (outcome = 'rate_limited' and (retry_after_seconds is null or retry_after_seconds not between 1 and 86400))
    or (outcome <> 'rate_limited' and retry_after_seconds is not null)
  then
    raise exception 'Invalid Discord completion outcome or retry delay' using errcode = '22023';
  end if;
  -- Recheck expiry after waiting for any in-flight queue update.
  perform from private.discord_notification_delivery q
    where q.event_id = target_event and q.lease_token = target_lease for update;
  if not found then return false; end if;
  finished_at := clock_timestamp();
  update private.discord_notification_delivery q set
    lease_token = null,
    last_outcome = outcome,
    delivered_at = case when outcome = 'sent' then finished_at end,
    failed_at = case when outcome = 'permanent' or (outcome <> 'sent' and q.attempts = 8) then finished_at end,
    available_at = finished_at + make_interval(secs =>
      greatest(coalesce(retry_after_seconds, 0), least(3600, 30 * (1 << (q.attempts - 1)))))
  where q.event_id = target_event and q.lease_token = target_lease and q.available_at > finished_at;
  return found;
end;
$$;
revoke all on function notification_dispatch.claim_discord(integer),
  notification_dispatch.finish_discord(uuid, uuid, text, integer) from public, anon, authenticated, service_role;
grant execute on function notification_dispatch.claim_discord(integer),
  notification_dispatch.finish_discord(uuid, uuid, text, integer) to hu_notification_consumer;
reset role;
revoke create on schema notification_dispatch from hu_notification_delivery;
