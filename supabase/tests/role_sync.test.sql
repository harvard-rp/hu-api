begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(23);
\ir fixtures/role-sync.psql

select ok(not has_schema_privilege('authenticated','role_sync','USAGE'), 'schema stays private');
select ok(not has_schema_privilege('hu_notification_consumer','role_sync','USAGE'), 'notification login cannot read role plans');
select ok(not has_schema_privilege('hu_role_sync_consumer','notification_dispatch','USAGE'), 'role login cannot use notification leases');
select ok(not has_table_privilege('hu_role_sync_consumer','private.character_reviews','SELECT'), 'consumer cannot read reviews');
select ok(not has_table_privilege('hu_role_sync_consumer','private.characters','UPDATE'), 'consumer cannot update characters');

grant hu_role_sync_consumer to postgres with inherit false, set true;
grant usage on schema extensions to hu_role_sync_consumer;
set local role hu_role_sync_consumer;
select is((select role_keys from role_sync.desired_roles('a010b000-0000-4000-8000-000000000001')),
  array['access:pass_rp','house:adams','house:cabot','rp:citizen','rp:staff_member','rp:student','rp:teacher'], 'union of Houses and RP kinds excludes drafts and archives');
select is((select role_keys from role_sync.desired_roles('a010b000-0000-4000-8000-000000000002')), array['access:no_sheet'],
  'player with no eligible character receives Sans Fiche');
select is((select discord_id from role_sync.player_page(null,1)), '990100000000000001','first page returns only the first identity');
select is((select discord_id from role_sync.player_page('a010b000-0000-4000-8000-000000000001',1)), '990100000000000002',
  'cursor advances without duplicate recipients');
select throws_ok($$select * from role_sync.player_page(null,101)$$, '22023', 'Role sync page size must be between 1 and 100', 'page is bounded');
reset role;

update private.characters set use_status='suspended' where right(id::text,2) in ('10','12','14') and id::text like 'a010b000%';
set local role hu_role_sync_consumer;
select is((select role_keys from role_sync.desired_roles('a010b000-0000-4000-8000-000000000001')),
  array['access:pass_rp','house:cabot','rp:staff_member','rp:student'], 'suspension removes only roles without another eligible source');
reset role;

-- Reduce to the draft, the suspended approvals and the archived refusal in the fixture.
update private.characters set use_status='suspended'
  where player_id='a010b000-0000-4000-8000-000000000001' and validation_status='approved';
set local role hu_role_sync_consumer;
select is((select role_keys from role_sync.desired_roles('a010b000-0000-4000-8000-000000000001')),
  array['access:no_sheet'], 'suspending the last eligible character replaces Pass RP with Sans Fiche');
reset role;

insert into private.character_reviews(character_id,player_id,reviewer_id,decision)
  values ('a010b000-0000-4000-8000-000000000017','a010b000-0000-4000-8000-000000000001',
    'a010b000-0000-4000-8000-000000000002','approved');
update private.characters c set validation_status=r.decision,current_review_id=r.id
  from private.character_reviews r where c.id=r.character_id and c.id='a010b000-0000-4000-8000-000000000017';
set local role hu_role_sync_consumer;
select is((select role_keys from role_sync.desired_roles('a010b000-0000-4000-8000-000000000001')),
  array['access:pass_rp','rp:citizen'], 'first eligible approval grants Pass RP');
select is((select role_keys from role_sync.desired_roles('a010b000-0000-4000-8000-000000000001')),
  array['access:pass_rp','rp:citizen'], 'repeated projection is unchanged');
reset role;

with refusal as (
  insert into private.character_reviews(character_id,player_id,reviewer_id,decision)
    values ('a010b000-0000-4000-8000-000000000017','a010b000-0000-4000-8000-000000000001',
      'a010b000-0000-4000-8000-000000000002','rejected') returning id
)
update private.characters set validation_status='rejected',current_review_id=(select id from refusal),refusal_count=1
  where id='a010b000-0000-4000-8000-000000000017';
set local role hu_role_sync_consumer;
select is((select role_keys from role_sync.desired_roles('a010b000-0000-4000-8000-000000000001')),
  array['access:no_sheet'], 'an unarchived refusal is ineligible');
reset role;

update private.characters set archived_at=now(),refusal_count=3
  where id='a010b000-0000-4000-8000-000000000017';
set local role hu_role_sync_consumer;
select is((select role_keys from role_sync.desired_roles('a010b000-0000-4000-8000-000000000001')),
  array['access:no_sheet'], 'archiving a refusal keeps it ineligible');
reset role;

set local role hu_role_sync_consumer;
select is((select count(*) from role_sync.player_page(null,100)), 2::bigint, 'admission alone does not authorize role changes');
select is((select count(*) from role_sync.desired_roles('a010b000-0000-4000-8000-000000000003')), 0::bigint,
  'an out-of-scope player yields no row, never an empty role set');
reset role;
update recette.configuration set mode='read_only';
set local role hu_role_sync_consumer;
select is((select count(*) from role_sync.player_page(null,100)), 0::bigint, 'read-only pauses enumeration');
select is((select count(*) from role_sync.desired_roles('a010b000-0000-4000-8000-000000000001')), 0::bigint,
  'read-only invalidates candidates already paged');
reset role;
update recette.configuration set mode='closed';
set local role hu_role_sync_consumer;
select is((select count(*) from role_sync.player_page(null,100)), 0::bigint, 'closed mode pauses role sync');
reset role;
update recette.configuration set mode='staff';
delete from recette.allowed_users where user_id='a010b000-0000-4000-8000-000000000101';
select is((select count(*) from recette.role_sync_participants),1::bigint,'admission revocation removes the enrolment');
insert into recette.allowed_users values ('a010b000-0000-4000-8000-000000000101');
set local role hu_role_sync_consumer;
select is((select count(*) from role_sync.desired_roles('a010b000-0000-4000-8000-000000000001')), 0::bigint,
  'readmission alone does not restart synchronization');
reset role;

select * from finish();
rollback;
