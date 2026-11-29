-- Preserve the legacy owner IDs and every delivery state, including in-flight leases.
set local lock_timeout = '5s';

alter table private.player_notifications
  add column id uuid,
  add column audience text not null default 'player'
    check (audience in ('player', 'staff_review', 'staff_reopen'));
alter table private.discord_notification_delivery add column id uuid;
update private.player_notifications set id = event_id;
update private.discord_notification_delivery set id = event_id;
alter table private.player_notifications
  drop constraint player_notifications_pkey,
  add primary key (id),
  add unique (id, event_id),
  add unique (event_id, recipient_id),
  add check ((audience = 'player') = (id = event_id));
alter table private.discord_notification_delivery
  drop constraint discord_notification_delivery_pkey,
  add primary key (id),
  add foreign key (id, event_id) references private.player_notifications(id, event_id) on delete cascade;
create unique index player_notification_one_owner on private.player_notifications (event_id)
  where audience = 'player';
drop index private.player_notifications_page;
create index player_notifications_page on private.player_notifications (recipient_id, created_at desc, id desc);
drop index private.discord_delivery_ready;
create index discord_delivery_ready on private.discord_notification_delivery (available_at, id)
  where delivered_at is null and failed_at is null;

-- Cohort lookup with narrowly scoped read grants, independent of JWT claims.
create role hu_notification_audience nologin noinherit nosuperuser nocreatedb nocreaterole noreplication nobypassrls;
grant hu_notification_audience to postgres with inherit false, set true;
grant usage, create on schema notification_dispatch to hu_notification_audience;
grant usage on schema private, recette to hu_notification_audience;
grant select (id, auth_user_id) on private.players to hu_notification_audience;
grant select (staff_actor_id, capability) on private.staff_capabilities to hu_notification_audience;
grant select (user_id) on recette.allowed_users to hu_notification_audience;
grant select (id, is_anonymous, banned_until) on auth.users to hu_notification_audience;
create policy notification_audience_player on private.players for select to hu_notification_audience using (true);
create policy notification_audience_capability on private.staff_capabilities
  for select to hu_notification_audience using (capability in ('characters.review', 'characters.reopen'));
create policy notification_audience_admission on recette.allowed_users for select to hu_notification_audience using (true);
create policy notification_audience_user on auth.users for select to hu_notification_audience using (true);

create function notification_dispatch.staff_recipients(audience text, target_recipient uuid default null)
returns setof uuid language sql stable security definer set search_path = ''
begin atomic
  select p.id from private.players p
  join recette.allowed_users a on a.user_id = p.auth_user_id
  join auth.users u on u.id = a.user_id and u.is_anonymous is false
    and (u.banned_until is null or u.banned_until <= statement_timestamp())
  join private.staff_capabilities c on c.staff_actor_id = p.id
    and c.capability = (case audience when 'staff_review' then 'characters.review'
      when 'staff_reopen' then 'characters.reopen' end)::private.staff_capability
  where target_recipient is null or p.id = target_recipient;
end;
alter function notification_dispatch.staff_recipients(text, uuid) owner to hu_notification_audience;
set local role hu_notification_audience;
revoke all on function notification_dispatch.staff_recipients(text, uuid) from public, anon, authenticated, service_role;
grant execute on function notification_dispatch.staff_recipients(text, uuid)
  to hu_notification_writer, hu_character_lifecycle, hu_notification_delivery;
reset role;
revoke create on schema notification_dispatch from hu_notification_audience;

grant create on schema notification_dispatch to hu_notification_writer;
set local role hu_notification_writer;
create or replace function notification_dispatch.emit(event_kind text, source_key uuid, recipient uuid, sheet uuid, house uuid default null)
returns void language plpgsql set search_path = '' as $$
declare
  event_key uuid := gen_random_uuid();
  staff_audience text := case event_kind when 'character_submitted' then 'staff_review'
    when 'character_reopening_requested' then 'staff_reopen' end;
  staff_recipient uuid;
  delivery_key uuid;
begin
  insert into private.character_events (id, kind, source_id, player_id, character_id, house_id)
    values (event_key, event_kind, source_key, recipient, sheet, house)
    on conflict do nothing;
  if found then
    insert into private.player_notifications (id, event_id, recipient_id) values (event_key, event_key, recipient);
    insert into private.discord_notification_delivery (id, event_id) values (event_key, event_key);
    if staff_audience is not null then
      for staff_recipient in
        select r.id from notification_dispatch.staff_recipients(staff_audience) r(id)
          where r.id <> recipient
      loop
        delivery_key := gen_random_uuid();
        insert into private.player_notifications (id, event_id, recipient_id, audience)
          values (delivery_key, event_key, staff_recipient, staff_audience);
        insert into private.discord_notification_delivery (id, event_id) values (delivery_key, event_key);
      end loop;
    end if;
  end if;
end;
$$;
revoke all on function notification_dispatch.emit(text, uuid, uuid, uuid, uuid) from public, anon, authenticated, service_role;
reset role;
revoke create on schema notification_dispatch from hu_notification_writer;

-- Inbox access is derived from the recipient, never from a claimed staff role.
create policy read_staff_notification_events on private.character_events for select to hu_character_lifecycle
  using (exists (select 1 from private.player_notifications n where n.event_id = character_events.id));
create policy limit_staff_notifications on private.player_notifications as restrictive for all to hu_character_lifecycle
  using (audience = 'player' or exists (select 1 from notification_dispatch.staff_recipients(audience, recipient_id)))
  with check (audience = 'player' or exists (select 1 from notification_dispatch.staff_recipients(audience, recipient_id)));

grant select (id, event_id, recipient_id, audience) on private.player_notifications to hu_notification_delivery;
grant select (kind, character_id, created_at) on private.character_events to hu_notification_delivery;
create policy dispatch_notification_recipients on private.player_notifications for select to hu_notification_delivery
  using (true);

grant create on schema notification_dispatch to hu_character_lifecycle;
set local role hu_character_lifecycle;
create or replace function notification_dispatch.inbox(operation text, page_size integer, before_id uuid, notification_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  include_staff boolean := operation in ('list_v2', 'unread_count_v2', 'mark_read_v2');
  base_operation text := case when include_staff then left(operation, -3) else operation end;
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

  case base_operation
    when 'list' then
      if notification_id is not null or limit_rows not between 1 and 50 then
        return jsonb_build_object('status', 'invalid_notification_request');
      end if;
      if before_id is not null then
        select n.created_at into cursor_time from private.player_notifications n
          where n.recipient_id = recipient and (include_staff or n.audience = 'player') and n.id = before_id;
        if not found then return jsonb_build_object('status', 'invalid_notification_request'); end if;
      end if;
      with page as (
        select n.id, n.audience, n.created_at, n.read_at, e.kind, e.character_id, e.house_id,
          row_number() over (order by n.created_at desc, n.id desc) as position
        from private.player_notifications n join private.character_events e on e.id = n.event_id
        where n.recipient_id = recipient and (include_staff or n.audience = 'player') and (before_id is null or (n.created_at, n.id) < (cursor_time, before_id))
        order by n.created_at desc, n.id desc limit limit_rows + 1
      )
      select jsonb_build_object('items', coalesce(jsonb_agg(jsonb_build_object(
        'id', id, 'kind', kind, 'characterId', character_id, 'houseId', house_id,
        'createdAt', created_at, 'readAt', read_at
      ) || case when include_staff then jsonb_build_object('audience', audience) else '{}'::jsonb end order by position) filter (where position <= limit_rows), '[]'::jsonb),
        'nextCursor', case when count(*) > limit_rows then
          (array_agg(id) filter (where position = limit_rows))[1] end)
      into result from page;
    when 'unread_count' then
      if page_size is not null or before_id is not null or notification_id is not null then
        return jsonb_build_object('status', 'invalid_notification_request');
      end if;
      select jsonb_build_object('unreadCount', count(*)) into result
        from private.player_notifications n where n.recipient_id = recipient and (include_staff or n.audience = 'player') and n.read_at is null;
    when 'mark_read' then
      if page_size is not null or before_id is not null or notification_id is null then
        return jsonb_build_object('status', 'invalid_notification_request');
      end if;
      update private.player_notifications n set read_at = coalesce(n.read_at, clock_timestamp())
        where n.recipient_id = recipient and (include_staff or n.audience = 'player') and n.id = notification_id returning n.read_at into read_time;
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

create or replace function public.player_notifications(
  operation text, page_size integer default null, before_id uuid default null, notification_id uuid default null
) returns jsonb language sql volatile security invoker set search_path = ''
begin atomic
  select case when gate.denial is null then
    notification_dispatch.inbox(operation, page_size, before_id, notification_id)
  else jsonb_build_object('status', gate.denial) end
  from recette.admission(case when operation in ('list', 'unread_count', 'list_v2', 'unread_count_v2') then false
    when operation in ('mark_read', 'mark_read_v2') then true end) gate(denial);
end;
revoke all on function public.player_notifications(text, integer, uuid, uuid) from public, anon, authenticated, service_role;
grant execute on function public.player_notifications(text, integer, uuid, uuid) to authenticated;

grant create on schema notification_dispatch to hu_notification_delivery;
set local role hu_notification_delivery;
create function notification_dispatch.claim_deliveries(batch_size integer, include_staff boolean)
returns table (delivery_id uuid, discord_id text, lease_token uuid, attempt integer, lease_expires_at timestamptz,
  kind text, character_id uuid, event_created_at timestamptz, audience text)
language plpgsql volatile security definer set search_path = '' as $$
declare
  claimed_at timestamptz;
begin
  if include_staff is null or batch_size is null or batch_size not between 1 and 25 then
    raise exception 'Discord batch size must be between 1 and 25' using errcode = '22023';
  end if;
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'Discord claims require read committed isolation' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock_shared(982721, 901);
  if not exists (select 1 from recette.configuration where singleton and mode = 'staff') then return; end if;
  claimed_at := clock_timestamp();
  with expired as (
    select q.id from private.discord_notification_delivery q
    join private.player_notifications n on n.id = q.id
    and (include_staff or n.audience = 'player')
    where q.delivered_at is null and q.failed_at is null and q.attempts = 8 and q.available_at <= claimed_at
    order by q.available_at, q.id limit batch_size for update of q skip locked
  )
  update private.discord_notification_delivery q
    set failed_at = claimed_at, lease_token = null, last_outcome = 'lease_expired'
    from expired where q.id = expired.id;

  return query
  with ready as (
    select q.id, p.discord_id, e.kind, e.character_id, e.created_at, n.audience from private.discord_notification_delivery q
    join private.character_events e on e.id = q.event_id
    join private.player_notifications n on n.id = q.id
    join private.players p on p.id = n.recipient_id
    and (n.audience = 'player' or (include_staff and exists (
      select 1 from notification_dispatch.staff_recipients(n.audience, n.recipient_id)
    )))
    where q.delivered_at is null and q.failed_at is null and q.attempts < 8 and q.available_at <= claimed_at
    order by q.available_at, q.id limit batch_size for update of q skip locked
  )
  update private.discord_notification_delivery q
    set attempts = q.attempts + 1, available_at = claimed_at + interval '2 minutes', lease_token = gen_random_uuid()
    from ready where q.id = ready.id
    returning q.id, ready.discord_id, q.lease_token, q.attempts, q.available_at,
      ready.kind, ready.character_id, ready.created_at, ready.audience;
end;
$$;

revoke all on function notification_dispatch.claim_deliveries(integer, boolean)
  from public, anon, authenticated, service_role;

-- The legacy worker only sees owner jobs. Its acknowledgment and nonce remain valid.
create or replace function notification_dispatch.claim_discord(batch_size integer default 10)
returns table (event_id uuid, discord_id text, lease_token uuid, attempt integer, lease_expires_at timestamptz)
language sql volatile security definer set search_path = ''
as $$
  select d.delivery_id, d.discord_id, d.lease_token, d.attempt, d.lease_expires_at
  from notification_dispatch.claim_deliveries(batch_size, false) d;
$$;

create function notification_dispatch.claim_discord_v2(batch_size integer default 10)
returns table (delivery_id uuid, discord_id text, lease_token uuid, attempt integer, lease_expires_at timestamptz,
  kind text, character_id uuid, event_created_at timestamptz, audience text)
language sql volatile security definer set search_path = ''
as $$
  select * from notification_dispatch.claim_deliveries(batch_size, true);
$$;
revoke all on function notification_dispatch.claim_discord_v2(integer) from public, anon, authenticated, service_role;
grant execute on function notification_dispatch.claim_discord_v2(integer) to hu_notification_consumer;

create or replace function notification_dispatch.finish_discord(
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
    where q.id = target_event and q.lease_token = target_lease for update;
  if not found then return false; end if;
  finished_at := clock_timestamp();
  update private.discord_notification_delivery q set
    lease_token = null,
    last_outcome = outcome,
    delivered_at = case when outcome = 'sent' then finished_at end,
    failed_at = case when outcome = 'permanent' or (outcome <> 'sent' and q.attempts = 8) then finished_at end,
    available_at = finished_at + make_interval(secs =>
      greatest(coalesce(retry_after_seconds, 0), least(3600, 30 * (1 << (q.attempts - 1)))))
  where q.id = target_event and q.lease_token = target_lease and q.available_at > finished_at;
  return found;
end;
$$;
reset role;
revoke create on schema notification_dispatch from hu_notification_delivery;
