\set ON_ERROR_STOP on
begin;
do $$
begin
  if exists (
    select 1 from pg_db_role_setting s cross join lateral unnest(s.setconfig) as c(setting)
    where (s.setrole = 0 or s.setrole = (select oid from pg_roles where rolname = 'authenticator'))
      and (s.setdatabase = 0 or s.setdatabase = (select oid from pg_database where datname = current_database()))
      and c.setting like 'pgrst.db_pre_request=%'
  ) then raise exception 'Existing PostgREST pre-request configuration requires an explicit composition plan'; end if;
end;
$$;
create schema hu_transition;
revoke all on schema hu_transition from public;
grant usage on schema hu_transition to anon, authenticated, service_role, authenticator;
create function hu_transition.gate() returns void
language plpgsql set search_path = '' as $$
begin
  case when current_setting('request.path', true) = '/rpc/current_player_context'
    and current_setting('request.method', true) in ('GET', 'POST') then return;
  when current_setting('request.path', true) = '/rpc/bootstrap_discord_player'
    and current_setting('request.method', true) = 'POST' then return;
  else raise sqlstate 'PT503' using message = 'Data API temporarily unavailable during the character deployment';
  end case;
end;
$$;
revoke all on function hu_transition.gate() from public;
grant execute on function hu_transition.gate() to anon, authenticated, service_role, authenticator;
alter role authenticator set pgrst.db_pre_request = 'hu_transition.gate';
notify pgrst, 'reload config';
commit;
