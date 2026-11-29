-- Enrolling an Auth account grants no admission or staff capability.
-- Removing admission also removes enrolment, including on later readmission.
create table recette.role_sync_participants (
  user_id uuid primary key references recette.allowed_users(user_id) on delete cascade
);
alter table recette.role_sync_participants enable row level security;
revoke all on recette.role_sync_participants from public, anon, authenticated, service_role;
create trigger role_sync_participant_write before insert or update or delete or truncate
  on recette.role_sync_participants for each statement execute function recette.serialize_change();

grant usage on schema recette to hu_role_sync_reader;
grant select (user_id) on recette.role_sync_participants to hu_role_sync_reader;
grant select (user_id) on recette.allowed_users to hu_role_sync_reader;
grant select (singleton, mode) on recette.configuration to hu_role_sync_reader;
grant select (auth_user_id) on private.players to hu_role_sync_reader;
create policy role_sync_participant_read on recette.role_sync_participants for select to hu_role_sync_reader using (true);
create policy role_sync_admission_read on recette.allowed_users for select to hu_role_sync_reader using (true);
create policy role_sync_mode_read on recette.configuration for select to hu_role_sync_reader using (true);
alter policy role_sync_players on private.players using (
  exists (select 1 from recette.configuration where singleton and mode = 'staff')
  and exists (
    select 1 from recette.role_sync_participants s join recette.allowed_users a using (user_id)
    where s.user_id = auth_user_id
  )
);

grant create on schema role_sync to hu_role_sync_reader;
set local role hu_role_sync_reader;

-- Both pagination and the last-moment lookup use identical RLS.
-- Use a fresh snapshot after waiting for an admission or mode change.
create or replace function role_sync.player_page(after_id uuid default null, page_size integer default 25)
returns table (player_id uuid, discord_id text)
language plpgsql volatile security definer set search_path = '' as $$
begin
  if page_size is null or page_size not between 1 and 100 then
    raise exception 'Role sync page size must be between 1 and 100' using errcode = '22023';
  end if;
  if current_setting('transaction_isolation') <> 'read committed' then return; end if;
  perform pg_advisory_xact_lock_shared(982721, 901);
  return query select p.id, p.discord_id from private.players p
    where after_id is null or p.id > after_id order by p.id limit page_size;
end;
$$;

create or replace function role_sync.desired_roles(target_id uuid)
returns table (discord_id text, role_keys text[])
language plpgsql volatile security definer set search_path = '' as $$
begin
  if current_setting('transaction_isolation') <> 'read committed' then return; end if;
  perform pg_advisory_xact_lock_shared(982721, 901);
  return query select p.discord_id, role_sync.keys(p.id) from private.players p where p.id = target_id;
end;
$$;
reset role;
revoke create on schema role_sync from hu_role_sync_reader;
