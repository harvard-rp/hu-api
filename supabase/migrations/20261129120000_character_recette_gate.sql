-- The linked player, session, ownership and HRP checks remain inside the
-- business functions. This boundary adds a separate environment permission.
create schema recette;
revoke all on schema recette from public, anon, authenticated, service_role;

create table recette.configuration (
  singleton boolean primary key default true check (singleton),
  mode text not null check (mode in ('closed', 'read_only', 'staff'))
);
insert into recette.configuration (mode) values ('closed');

create table recette.allowed_users (
  user_id uuid primary key references auth.users(id) on delete cascade
);
alter table recette.configuration enable row level security;
alter table recette.allowed_users enable row level security;
revoke all on recette.configuration, recette.allowed_users from public, anon, authenticated, service_role;

create role hu_recette_guard nologin noinherit nosuperuser nocreatedb nocreaterole noreplication nobypassrls;
grant hu_recette_guard to postgres with inherit false, set true;
grant usage, create on schema recette to hu_recette_guard;
grant select on recette.configuration to hu_recette_guard;
grant select (user_id) on recette.allowed_users to hu_recette_guard;
create policy read_recette_configuration on recette.configuration for select to hu_recette_guard using (true);
create policy read_own_recette_grant on recette.allowed_users for select to hu_recette_guard
  using (user_id = (select auth.uid()));

-- Shared admission lasts for the whole request transaction. An operator close
-- or revoke waits for admitted calls, and a newly admitted call sees the change.
create function recette.serialize_change() returns trigger
language plpgsql set search_path = '' as $$
begin
  perform pg_advisory_xact_lock(982721, 901);
  return null;
end;
$$;
revoke all on function recette.serialize_change() from public, anon, authenticated, service_role;
create trigger recette_mode_write before insert or update or delete or truncate
  on recette.configuration for each statement execute function recette.serialize_change();
create trigger recette_allowlist_write before insert or update or delete or truncate
  on recette.allowed_users for each statement execute function recette.serialize_change();

set local role hu_recette_guard;
create function recette.admission(writes boolean) returns text
language plpgsql volatile security definer set search_path = '' as $$
declare
  current_mode text;
begin
  if writes is null or current_setting('transaction_isolation') <> 'read committed' then
    return 'unavailable';
  end if;
  perform pg_advisory_xact_lock_shared(982721, 901);
  select mode into current_mode from recette.configuration where singleton;
  if current_mode is null or current_mode = 'closed' or (writes and current_mode <> 'staff') then
    return 'unavailable';
  end if;
  if not exists (select 1 from recette.allowed_users) then
    return 'recette_forbidden';
  end if;
  return null;
end;
$$;
revoke all on function recette.admission(boolean) from public, anon, authenticated, service_role;
grant execute on function recette.admission(boolean) to postgres, authenticated;
reset role;
revoke create on schema recette from hu_recette_guard;

-- SQL-standard bodies bind private objects at definition time. The Data API
-- continues to expose only the public facades. Classify every operation here.
create or replace function public.player_characters(
  operation text, target_id uuid default null, expected_revision uuid default null, fields jsonb default null
) returns jsonb language sql volatile security invoker set search_path = ''
begin atomic
  select case when gate.denial is null then
    character_lifecycle.character_request(operation, target_id, expected_revision, fields)
  else jsonb_build_object('status', gate.denial) end
  from recette.admission(case when operation in ('list', 'archives', 'capacity', 'detail') then false
    when operation in ('create', 'edit', 'submit') then true end) gate(denial);
end;

create or replace function public.player_character_catalog(catalog text)
returns jsonb language sql volatile security invoker set search_path = ''
begin atomic
  select case when gate.denial is null then character_lifecycle.catalog_request(catalog)
    else jsonb_build_object('status', gate.denial) end
  from recette.admission(false) gate(denial);
end;

create or replace function public.player_character_review_history(target_id uuid)
returns jsonb language sql volatile security invoker set search_path = ''
begin atomic
  select case when gate.denial is null then character_review.owner_history(target_id)
    else jsonb_build_object('status', gate.denial) end
  from recette.admission(false) gate(denial);
end;

create or replace function public.staff_character_reviews(
  operation text, target_id uuid default null, page_size integer default null,
  after_id uuid default null, decision_input jsonb default null
) returns jsonb language sql volatile security invoker set search_path = ''
begin atomic
  select case when gate.denial is null then
    character_review.staff_request(operation, target_id, page_size, after_id, decision_input)
  else jsonb_build_object('status', gate.denial) end
  from recette.admission(case when operation in ('queue', 'detail', 'history') then false
    when operation = 'decide' then true end) gate(denial);
end;

create or replace function public.character_reopening(
  operation text, target_id uuid default null, args jsonb default null,
  page_size integer default null, after_id uuid default null
) returns jsonb language sql volatile security invoker set search_path = ''
begin atomic
  select case when gate.denial is null then
    character_review.reopening_request(operation, target_id, args, page_size, after_id)
  else jsonb_build_object('status', gate.denial) end
  from recette.admission(case when operation in ('owner_history', 'staff_archives', 'staff_detail', 'staff_history') then false
    when operation in ('request', 'resolve') then true end) gate(denial);
end;
