begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

create temp view people as
select i, format('da040000-0000-4000-8000-%s', lpad(i::text,12,'0'))::uuid as auth_id,
  format('db040000-0000-4000-8000-%s', lpad(i::text,12,'0'))::uuid as player_id,
  format('dc040000-0000-4000-8000-%s', lpad(i::text,12,'0'))::uuid as session_id
from generate_series(1,5) i;
insert into auth.users(id,is_anonymous) select auth_id,false from people;
insert into auth.sessions(id,user_id) select session_id,auth_id from people;
insert into private.players(id,auth_user_id,discord_id) select player_id,auth_id,(984000000000000000+i)::text from people;
insert into recette.allowed_users select auth_id from people where i <> 5;
insert into private.staff_actors(player_id) select player_id from people;
insert into private.staff_capabilities(staff_actor_id,capability)
  select player_id,'characters.review' from people where i in (1,2,3,5);
insert into private.staff_capabilities(staff_actor_id,capability)
  select player_id,'characters.reopen' from people where i in (1,4);
update recette.configuration set mode = 'staff';

create function pg_temp.get_inbox(person integer, operation text default 'list_v2', target uuid default null)
returns jsonb language plpgsql as $$
declare result jsonb;
begin
  perform set_config('request.jwt.claims', (select jsonb_build_object('sub',auth_id,'session_id',session_id,
    'role','authenticated','aud','authenticated','is_anonymous',false,'exp',extract(epoch from now()+interval '1 hour'))
    from pg_temp.people where i=person)::text, true);
  set local role authenticated;
  select public.player_notifications(operation, notification_id => target) into result;
  reset role;
  return result;
end;
$$;

insert into private.characters(id,player_id,kind)
  select 'da040000-0000-4000-8000-100000000001', player_id, 'citizen' from people where i=1;
update private.characters set validation_status='submitted' where id='da040000-0000-4000-8000-100000000001';
update private.characters set validation_status='submitted' where id='da040000-0000-4000-8000-100000000001';
select is((select count(*) from private.character_events), 1::bigint, 'one event for an unchanged submitted state');
select is((select count(*) from private.player_notifications), 3::bigint, 'one owner and two admitted reviewers');
select is((select count(distinct id) from private.discord_notification_delivery), 3::bigint, 'each recipient has its own delivery identity');
select is(pg_temp.get_inbox(1)#>>'{data,items,0,audience}', 'player', 'owner receives only the personal notification');
select is(pg_temp.get_inbox(2)#>>'{data,items,0,audience}', 'staff_review', 'first reviewer can list the alert');
select is(pg_temp.get_inbox(3)#>>'{data,items,0,audience}', 'staff_review', 'second reviewer can list the alert');
select is(pg_temp.get_inbox(4)#>'{data,items}', '[]'::jsonb, 'reopening capability does not grant review alerts');
select is(pg_temp.get_inbox(5)->>'status', 'recette_forbidden', 'reviewer without admission is excluded');
select is(pg_temp.get_inbox(2,'list')#>'{data,items}', '[]'::jsonb, 'legacy clients receive personal notifications only');
select ok(not (pg_temp.get_inbox(1,'list')#>'{data,items,0}') ? 'audience', 'legacy payload has no audience key');

create temp view reviewer_notification as
select n.id from private.player_notifications n join people p on p.player_id=n.recipient_id
where p.i=2 and n.audience='staff_review';
select is(pg_temp.get_inbox(3,'mark_read_v2',(select id from reviewer_notification))->>'status',
  'notification_not_found', 'another reviewer cannot mutate this receipt');
select is(pg_temp.get_inbox(2,'mark_read_v2',(select id from reviewer_notification))->>'status',
  'ok', 'authorized reviewer can mark read');
select is(pg_temp.get_inbox(2,'unread_count_v2')#>>'{data,unreadCount}', '0', 'staff read receipt clears its unread count');
delete from private.staff_capabilities where staff_actor_id=(select player_id from people where i=2) and capability='characters.review';
select is(pg_temp.get_inbox(2)#>'{data,items}', '[]'::jsonb, 'same session loses its staff alerts after revocation');
select is(pg_temp.get_inbox(2,'mark_read_v2',(select id from reviewer_notification))->>'status',
  'notification_not_found', 'revoked reviewer cannot access its old receipt');

-- Use the same transactional emit entry point as the reopening trigger.
set local role hu_notification_writer;
select notification_dispatch.emit('character_reopening_requested',
  'da040000-0000-4000-8000-100000000002', 'db040000-0000-4000-8000-000000000001',
  'da040000-0000-4000-8000-100000000001');
reset role;
select is(pg_temp.get_inbox(4)#>>'{data,items,0,audience}', 'staff_reopen', 'reopening capability gets a reopening alert');
select is(jsonb_array_length(pg_temp.get_inbox(3)#>'{data,items}'), 1, 'review alone does not get reopening alerts');
select is(jsonb_array_length(pg_temp.get_inbox(1)#>'{data,items}'), 2, 'owner with both capabilities has no duplicate staff alerts');

grant hu_notification_consumer to postgres with inherit false, set true;
grant usage on schema extensions to hu_notification_consumer;
set local role hu_notification_consumer;
select is((select count(*) from notification_dispatch.claim_discord()), 2::bigint, 'legacy worker gets only owner jobs');
select is((select array_agg(d.audience order by d.audience) from notification_dispatch.claim_discord_v2() d),
  array['staff_reopen','staff_review']::text[], 'new worker gets two distinct staff jobs and skips revoked reviewer');
select is((select count(*) from notification_dispatch.claim_discord_v2()), 0::bigint, 'active leases and revoked reviewer are not reclaimed');
reset role;
select is((select q.attempts from private.discord_notification_delivery q where q.id=(select id from reviewer_notification)),
  0,'revoked reviewer delivery never leased');

select * from finish();
rollback;
