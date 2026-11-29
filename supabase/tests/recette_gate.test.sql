begin;
create extension if not exists pgtap with schema extensions;
set local search_path to public, extensions;
select plan(6);
select is((select mode from recette.configuration), 'closed', 'default is closed');
select is((select count(*)::integer from recette.allowed_users), 0, 'migration grants no admission');
select ok(not has_schema_privilege('authenticated', 'recette', 'USAGE'), 'gate schema is private');
select ok(not has_table_privilege('authenticated', 'recette.configuration', 'UPDATE')
  and not has_table_privilege('authenticated', 'recette.allowed_users', 'INSERT'), 'clients cannot open the gate');
select ok(not has_function_privilege('anon', 'recette.admission(boolean)', 'EXECUTE'), 'anonymous cannot call the guard');
select ok(not exists (select 1 from pg_roles where rolname = 'hu_recette_guard'
  and (rolcanlogin or rolbypassrls or rolsuper)), 'guard is no-login, scoped by RLS');
select * from finish();
rollback;
