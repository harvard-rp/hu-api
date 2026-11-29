\set ON_ERROR_STOP on
begin read only;
select current_setting('server_version') as postgres_version;
select version, name from supabase_migrations.schema_migrations order by version;
select (select count(*) from private.players) players,
  (select count(*) from private.characters) characters,
  (select count(*) from private.character_reviews) reviews,
  (select count(*) from auth.sessions) session_rows,
  (select count(*) from signup_guard.discord_allowlist) discord_signup_entries;
select capability, count(*) from private.staff_capabilities group by capability order by capability;
select n.nspname, c.relname, c.relrowsecurity
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname in ('private', 'signup_guard', 'recette') and c.relkind = 'r'
order by n.nspname, c.relname;
select schemaname, tablename, policyname, cmd, roles
from pg_policies where schemaname in ('private', 'signup_guard', 'recette', 'public')
order by schemaname, tablename, policyname;
select to_regprocedure('signup_guard.before_user_created(jsonb)') is not null as signup_hook_function_exists,
  to_regnamespace('recette') is not null as permanent_gate_exists;
select exists (select 1 from pg_db_role_setting s cross join lateral unnest(s.setconfig) as c(setting)
    where (s.setrole = 0 or s.setrole = (select oid from pg_roles where rolname = 'authenticator'))
      and (s.setdatabase = 0 or s.setdatabase = (select oid from pg_database where datname = current_database()))
      and c.setting like 'pgrst.db_pre_request=%') as custom_pre_request_configured;
commit;
