\set ON_ERROR_STOP on
begin;
set local lock_timeout = '15s';
delete from recette.allowed_users where user_id = :'user_id'::uuid;
commit;
