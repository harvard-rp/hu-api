\set ON_ERROR_STOP on
begin;
set local lock_timeout = '15s';
-- Verify the account through trusted operator records before running this file.
-- The operator supplies an Auth user UUID, never Discord metadata or a JWT.
insert into recette.allowed_users (user_id)
select auth_user_id from private.players where auth_user_id = :'user_id'::uuid
and exists (select 1 from auth.users u where u.id = auth_user_id and u.is_anonymous is false);
\if :ROW_COUNT
  commit;
\else
  rollback;
  do $$begin raise exception 'No eligible linked account'; end$$;
\endif
