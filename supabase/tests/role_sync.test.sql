begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(11);
\ir fixtures/role-sync.sql

select ok(not has_schema_privilege('authenticated','role_sync','USAGE'), 'schema stays private');
select ok(not has_schema_privilege('hu_notification_consumer','role_sync','USAGE'), 'notification login cannot read role plans');
select ok(not has_schema_privilege('hu_role_sync_consumer','notification_dispatch','USAGE'), 'role login cannot use notification leases');
select ok(not has_table_privilege('hu_role_sync_consumer','private.character_reviews','SELECT'), 'consumer cannot read reviews');
select ok(not has_table_privilege('hu_role_sync_consumer','private.characters','UPDATE'), 'consumer cannot update characters');

grant hu_role_sync_consumer to postgres with inherit false, set true;
grant usage on schema extensions to hu_role_sync_consumer;
set local role hu_role_sync_consumer;
select is((select role_keys from role_sync.desired_roles('a010b000-0000-4000-8000-000000000001')),
  array['house:adams','house:cabot','rp:citizen','rp:staff_member','rp:student','rp:teacher'], 'union of Houses and RP kinds excludes drafts and archives');
select is((select role_keys from role_sync.desired_roles('a010b000-0000-4000-8000-000000000002')), array[]::text[],
  'player with no eligible character remains visible for removals');
select is((select discord_id from role_sync.player_page(null,1)), '990100000000000001','first page returns only the first identity');
select is((select discord_id from role_sync.player_page('a010b000-0000-4000-8000-000000000001',1)), '990100000000000002',
  'cursor advances without duplicate recipients');
select throws_ok($$select * from role_sync.player_page(null,101)$$, '22023', 'Role sync page size must be between 1 and 100', 'page is bounded');
reset role;

update private.characters set use_status='suspended' where right(id::text,2) in ('10','12','14') and id::text like 'a010b000%';
set local role hu_role_sync_consumer;
select is((select role_keys from role_sync.desired_roles('a010b000-0000-4000-8000-000000000001')),
  array['house:cabot','rp:staff_member','rp:student'], 'suspension removes only roles without another eligible source');
reset role;

select * from finish();
rollback;
