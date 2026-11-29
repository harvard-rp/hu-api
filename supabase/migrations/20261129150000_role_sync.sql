create schema role_sync;
revoke all on schema role_sync from public, anon, authenticated, service_role;

create role hu_role_sync_reader nologin noinherit nosuperuser nocreatedb nocreaterole noreplication nobypassrls;
create role hu_role_sync_consumer nologin noinherit nosuperuser nocreatedb nocreaterole noreplication nobypassrls;
grant hu_role_sync_reader to postgres with inherit false, set true;
grant usage on schema role_sync to hu_role_sync_consumer;
grant usage, create on schema role_sync to hu_role_sync_reader;
grant usage on schema private to hu_role_sync_reader;
grant select (id, discord_id) on private.players to hu_role_sync_reader;
grant select (player_id, kind, house_id, validation_status, use_status, archived_at)
  on private.characters to hu_role_sync_reader;
grant select (id, slug) on public.houses to hu_role_sync_reader;
create policy role_sync_players on private.players for select to hu_role_sync_reader using (true);
create policy role_sync_eligible on private.characters for select to hu_role_sync_reader using (
  validation_status = 'approved' and use_status = 'active' and archived_at is null
);
create policy role_sync_house_keys on public.houses for select to hu_role_sync_reader using (true);

set local role hu_role_sync_reader;
create function role_sync.keys(player uuid) returns text[]
language sql stable set search_path = ''
begin atomic
  select coalesce(array_agg(distinct k.key order by k.key), array[]::text[])
  from private.characters c
  left join public.houses h on h.id = c.house_id and c.kind = 'student'
  cross join lateral (values ('rp:' || c.kind::text), ('house:' || h.slug)) k(key)
  where c.player_id = player and k.key is not null
    and c.validation_status = 'approved' and c.use_status = 'active' and c.archived_at is null;
end;

create function role_sync.player_page(after_id uuid default null, page_size integer default 25)
returns table (player_id uuid, discord_id text)
language plpgsql stable security definer set search_path = '' as $$
begin
  if page_size is null or page_size not between 1 and 100 then
    raise exception 'Role sync page size must be between 1 and 100' using errcode = '22023';
  end if;
  return query select p.id, p.discord_id from private.players p
    where after_id is null or p.id > after_id order by p.id limit page_size;
end;
$$;

create function role_sync.desired_roles(target_id uuid)
returns table (discord_id text, role_keys text[])
language sql stable security definer set search_path = ''
begin atomic
  select p.discord_id, role_sync.keys(p.id) from private.players p where p.id = target_id;
end;

revoke all on function role_sync.keys(uuid), role_sync.player_page(uuid, integer), role_sync.desired_roles(uuid)
  from public, anon, authenticated, service_role;
grant execute on function role_sync.player_page(uuid, integer), role_sync.desired_roles(uuid)
  to hu_role_sync_consumer;
reset role;
revoke create on schema role_sync from hu_role_sync_reader;
