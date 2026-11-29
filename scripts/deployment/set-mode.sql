\set ON_ERROR_STOP on
begin;
set local lock_timeout = '15s';
-- psql literal quoting treats invalid modes as data. The table check rejects them.
with changed as (
  update recette.configuration set mode = :'next' where singleton and mode = :'previous'
  returning mode
)
select count(*) = 1 as updated from changed \gset
\if :updated
  select mode from recette.configuration where singleton;
  commit;
\else
  rollback;
  \echo Refusing transition from an unexpected gate state.
  do $$begin raise exception 'Unexpected recette gate state'; end$$;
\endif
