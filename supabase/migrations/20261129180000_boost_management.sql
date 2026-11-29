create schema boost_management;
revoke all on schema boost_management from public, anon, authenticated, service_role;

create table private.boost_observations (
  player_id uuid primary key references private.players(id) on delete cascade,
  status text not null check (status in ('boosting', 'not_boosting', 'absent')),
  observed_at timestamptz not null
);
alter table private.boost_observations enable row level security;
revoke all on private.boost_observations from public, anon, authenticated, service_role;

create role hu_boost_staff nologin noinherit nobypassrls;
create role hu_boost_observer nologin noinherit nobypassrls;
create role hu_boost_consumer nologin noinherit nobypassrls;
grant hu_boost_staff, hu_boost_observer to postgres with inherit false, set true;
grant usage, create on schema boost_management to hu_boost_staff, hu_boost_observer;
grant usage on schema boost_management to hu_boost_consumer;
grant usage on schema private, recette to hu_boost_staff, hu_boost_observer;
grant usage on schema character_lifecycle to hu_boost_staff;

grant execute on function character_lifecycle.session_user_id() to hu_boost_staff;
grant select (id, is_anonymous, banned_until) on auth.users to hu_boost_staff;
grant select (id, user_id, not_after) on auth.sessions to hu_boost_staff;
create policy boost_staff_auth_user on auth.users for select to hu_boost_staff using (id = (select auth.uid()));
create policy boost_staff_auth_session on auth.sessions for select to hu_boost_staff using (user_id = (select auth.uid()));
grant select (id, discord_id, auth_user_id) on private.players to hu_boost_staff, hu_boost_observer;
grant select (user_id) on recette.allowed_users to hu_boost_staff, hu_boost_observer;
grant select (singleton, mode) on recette.configuration to hu_boost_observer;
create policy boost_observer_mode on recette.configuration for select to hu_boost_observer using (true);
create policy boost_admissions on recette.allowed_users for select to hu_boost_staff, hu_boost_observer using (true);
create policy boost_players on private.players for select to hu_boost_staff, hu_boost_observer
  using (exists (select 1 from recette.allowed_users a where a.user_id = auth_user_id));
grant select (staff_actor_id, capability) on private.staff_capabilities to hu_boost_staff;
create policy boost_capability on private.staff_capabilities for select to hu_boost_staff
  using (capability = 'boosts.manage' and exists (
    select 1 from private.players p where p.id = staff_actor_id and p.auth_user_id = (select auth.uid())));
grant select (player_id, archived_at) on private.characters to hu_boost_staff;
create policy boost_usage on private.characters for select to hu_boost_staff using (true);
grant select (player_id, allowed_slots, confirmed_active_boosts) on private.player_slot_capacity to hu_boost_staff;
grant select (player_id, revision, confirmed_active_boosts, confirmed_by, reason, confirmed_at),
  insert (player_id, confirmed_active_boosts, confirmed_by, reason)
  on private.boost_confirmations to hu_boost_staff;
create policy boost_history on private.boost_confirmations for select to hu_boost_staff using (true);
create policy boost_append on private.boost_confirmations for insert to hu_boost_staff
  with check (exists (
    select 1 from private.players p join private.staff_capabilities c on c.staff_actor_id = p.id
    where p.id = confirmed_by and p.auth_user_id = (select auth.uid()) and c.capability = 'boosts.manage'
  ) and exists (select 1 from private.players p where p.id = player_id));
grant execute on function private.lock_character_capacity(uuid) to hu_boost_staff;
grant select on private.boost_observations to hu_boost_staff, hu_boost_observer;
grant insert (player_id, status, observed_at), update (status, observed_at)
  on private.boost_observations to hu_boost_observer;
create policy boost_observation_read on private.boost_observations for select to hu_boost_staff, hu_boost_observer
  using (exists (select 1 from private.players p where p.id = player_id));
create policy boost_observation_insert on private.boost_observations for insert to hu_boost_observer
  with check (exists (select 1 from private.players p where p.id = player_id));
create policy boost_observation_update on private.boost_observations for update to hu_boost_observer
  using (exists (select 1 from private.players p where p.id = player_id));

set local role hu_boost_staff;
create function boost_management.staff_request(
  operation text, target uuid, search text, after_player uuid, before_revision text,
  expected_revision text, boost_count integer, motivation text
) returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  caller uuid := character_lifecycle.session_user_id();
  actor uuid;
  current_revision text;
  current_count integer;
  value jsonb;
begin
  if caller is null then return jsonb_build_object('status', 'unauthenticated'); end if;
  select p.id into actor from private.players p join private.staff_capabilities c on c.staff_actor_id = p.id
    where p.auth_user_id = caller and c.capability = 'boosts.manage';
  if actor is null then return jsonb_build_object('status', 'boost_forbidden'); end if;
  if operation = 'search' then
    if search is null or not (search ~ '^[0-9]{3,20}$' or search ~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$') then
      return jsonb_build_object('status', 'invalid_request');
    end if;
    select coalesce(jsonb_agg(jsonb_build_object('playerId', id, 'discordId', discord_id) order by id), '[]'::jsonb)
      into value from (select p.id,p.discord_id from private.players p
        where (p.id::text = lower(search) or p.discord_id like search || '%')
          and (after_player is null or p.id > after_player) order by p.id limit 25) page;
    return jsonb_build_object('status', 'ok', 'data', value);
  end if;
  if target is null or operation not in ('detail', 'confirm')
    or (before_revision is not null and before_revision !~ '^[0-9]{1,19}$') then
    return jsonb_build_object('status', 'invalid_request');
  end if;
  perform private.lock_character_capacity(target);
  if character_lifecycle.session_user_id() is distinct from caller then
    return jsonb_build_object('status','unauthenticated');
  end if;
  if not exists (select 1 from private.staff_capabilities where staff_actor_id=actor and capability='boosts.manage') then
    return jsonb_build_object('status','boost_forbidden');
  end if;
  if not exists (select 1 from private.players where id = target) then
    return jsonb_build_object('status', 'boost_player_not_found');
  end if;
  select revision::text, confirmed_active_boosts into current_revision,current_count
    from private.boost_confirmations b where b.player_id=target order by b.revision desc limit 1;
  current_revision := coalesce(current_revision,'0');
  current_count := coalesce(current_count,0);

  if operation = 'confirm' then
    if boost_count is null or boost_count < 0 or expected_revision is null
      or motivation is null or motivation !~ '[^[:space:]]' or char_length(btrim(motivation)) not between 1 and 500 then
      return jsonb_build_object('status','invalid_request');
    end if;
    if current_revision <> expected_revision then
      return jsonb_build_object('status','revision_conflict');
    end if;
    if current_count <> boost_count then
      insert into private.boost_confirmations(player_id, confirmed_active_boosts, confirmed_by, reason)
        values(target, boost_count, actor, btrim(motivation))
        returning revision::text into current_revision;
    end if;
  end if;

  select jsonb_build_object(
    'playerId',p.id,'discordId',p.discord_id,'revision',current_revision,
    'confirmed',cap.confirmed_active_boosts,'total',cap.allowed_slots,'used',slots.used,
    'available',greatest(cap.allowed_slots-slots.used,0),'over',greatest(slots.used-cap.allowed_slots,0),
    'observation',case when o.status is not null then jsonb_build_object('status',o.status,'observedAt',o.observed_at,
      'stale',o.observed_at < statement_timestamp()-interval '30 minutes') end,
    'history',history.entries
  ) into value from private.players p join private.player_slot_capacity cap on cap.player_id=p.id
  left join private.boost_observations o on o.player_id=p.id
  cross join lateral (select count(*) as used from private.characters c where c.player_id=p.id and c.archived_at is null) slots
  cross join lateral (
    select coalesce(jsonb_agg(jsonb_build_object('revision', h.revision::text, 'previous', h.previous,
      'confirmed',h.confirmed_active_boosts,'actorId',h.confirmed_by,'at',h.confirmed_at,'reason',h.reason)
      order by h.revision desc),'[]'::jsonb) as entries
    from (
      select b.*, coalesce((select older.confirmed_active_boosts from private.boost_confirmations older
        where older.player_id=p.id and older.revision<b.revision order by older.revision desc limit 1),0) as previous
      from (select revision, confirmed_active_boosts, confirmed_by, confirmed_at, reason from private.boost_confirmations
        where player_id=p.id and (before_revision is null or revision::numeric < before_revision::numeric)
        order by revision desc limit 25) b
    ) h
  ) history where p.id=target;
  return jsonb_build_object('status','ok','data',value);
end;
$$;
revoke all on function boost_management.staff_request(text,uuid,text,uuid,text,text,integer,text) from public, anon, authenticated, service_role;
grant execute on function boost_management.staff_request(text,uuid,text,uuid,text,text,integer,text) to authenticated, postgres;
reset role;

create function public.staff_boosts(
  operation text, target uuid default null, search text default null, after_player uuid default null,
  before_revision text default null, expected_revision text default null, boost_count integer default null, motivation text default null
) returns jsonb language sql volatile security invoker set search_path = ''
begin atomic
  select case when gate.denial is null then boost_management.staff_request(operation,target,search,after_player,
    before_revision,expected_revision,boost_count,motivation)
    else jsonb_build_object('status',gate.denial) end
  from recette.admission(case when operation in ('search','detail') then false when operation='confirm' then true end) gate(denial);
end;
revoke all on function public.staff_boosts(text,uuid,text,uuid,text,text,integer,text) from public, anon, authenticated, service_role;
grant execute on function public.staff_boosts(text,uuid,text,uuid,text,text,integer,text) to authenticated;

set local role hu_boost_observer;
create function boost_management.candidates(after_player uuid)
returns table (player_id uuid, discord_id text)
language plpgsql volatile security definer set search_path = '' as $$
begin
  if current_setting('transaction_isolation') <> 'read committed' then return; end if;
  perform pg_advisory_xact_lock_shared(982721,901);
  if not exists (select 1 from recette.configuration where singleton and mode='staff') then return; end if;
  return query select p.id,p.discord_id from private.players p
    where after_player is null or p.id > after_player order by p.id limit 25;
end;
$$;

create function boost_management.observe(target uuid, identity text, signal text, checked_at timestamptz)
returns boolean language plpgsql volatile security definer set search_path = '' as $$
begin
  if current_setting('transaction_isolation') <> 'read committed'
    or checked_at is null or checked_at > clock_timestamp()+interval '30 seconds'
    or checked_at < clock_timestamp()-interval '5 minutes' or signal is null
    or signal not in ('boosting','not_boosting','absent') then return false; end if;
  perform pg_advisory_xact_lock_shared(982721,901);
  if not exists (select 1 from recette.configuration where singleton and mode='staff')
    or not exists (select 1 from private.players where id=target and discord_id=identity) then return false; end if;
  insert into private.boost_observations(player_id,status,observed_at) values(target,signal,checked_at)
    on conflict(player_id) do update set status=excluded.status, observed_at=excluded.observed_at
    where private.boost_observations.observed_at < excluded.observed_at;
  return found;
end;
$$;
revoke all on function boost_management.candidates(uuid), boost_management.observe(uuid,text,text,timestamptz)
  from public, anon, authenticated, service_role;
grant execute on function boost_management.candidates(uuid), boost_management.observe(uuid,text,text,timestamptz) to hu_boost_consumer;
reset role;
revoke create on schema boost_management from hu_boost_staff, hu_boost_observer;
