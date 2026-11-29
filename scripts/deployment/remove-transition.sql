\set ON_ERROR_STOP on
begin;
do $$
begin
  if not exists (select 1 from recette.configuration where singleton and mode = 'closed') then
    raise exception 'The permanent recette gate must be closed before lifting the transition barrier';
  end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticator'
    and 'pgrst.db_pre_request=hu_transition.gate' = any(rolconfig)) then
    raise exception 'Transition hook is not the expected configuration';
  end if;
end;
$$;
alter role authenticator reset pgrst.db_pre_request;
notify pgrst, 'reload config';
commit;
-- Keep the function during the reload so an instance with stale configuration
-- still denies operations. It can be left dormant for the deployment audit.
