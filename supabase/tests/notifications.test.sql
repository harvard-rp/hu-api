begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(40);

insert into auth.users (id, is_anonymous) values
  ('c0100000-0000-4000-8000-000000000001', false),
  ('c0100000-0000-4000-8000-000000000002', false);
insert into auth.sessions (id, user_id) values
  ('c0100000-0000-4000-8000-000000000003', 'c0100000-0000-4000-8000-000000000001'),
  ('c0100000-0000-4000-8000-000000000004', 'c0100000-0000-4000-8000-000000000002');
insert into private.players (id, discord_id, auth_user_id) values
  ('c0100000-0000-4000-8000-000000000005', '990100000000000001', 'c0100000-0000-4000-8000-000000000001'),
  ('c0100000-0000-4000-8000-000000000006', '990100000000000002', 'c0100000-0000-4000-8000-000000000002');
insert into recette.allowed_users select id from auth.users where id::text like 'c010%';
insert into private.characters (id, player_id, kind) values
  ('c0100000-0000-4000-8000-000000000007', 'c0100000-0000-4000-8000-000000000005', 'citizen');
create function pg_temp.inbox(person integer, op text, size integer default null, cursor_id uuid default null, target uuid default null)
returns jsonb language plpgsql as $$
declare result jsonb;
begin
  perform set_config('request.jwt.claims', jsonb_build_object(
    'sub', 'c0100000-0000-4000-8000-00000000000' || person,
    'session_id', 'c0100000-0000-4000-8000-00000000000' || (person + 2),
    'exp', extract(epoch from now() + interval '5 minutes'),
    'role', 'authenticated', 'aud', 'authenticated', 'is_anonymous', false
  )::text, true);
  set local role authenticated;
  select public.player_notifications(op, size, cursor_id, target) into result;
  reset role;
  return result;
end;
$$;

select is(pg_temp.inbox(1, 'list')->>'status', 'unavailable', 'the closed gate blocks inbox reads');
update recette.configuration set mode = 'staff';
select is(pg_temp.inbox(1, 'unread_count')#>>'{data,unreadCount}', '0', 'a draft produces no notification');

savepoint rolled_back_submit;
update private.characters set validation_status = 'submitted' where id = 'c0100000-0000-4000-8000-000000000007';
rollback to rolled_back_submit;
select is((select count(*) from private.character_events), 0::bigint, 'rollback discards the outbox event');
select is((select count(*) from private.player_notifications), 0::bigint, 'rollback discards the inbox row');
select is((select count(*) from private.discord_notification_delivery), 0::bigint, 'rollback discards Discord work');

savepoint failed_queue;
revoke insert on private.discord_notification_delivery from hu_notification_writer;
select throws_ok(
  $$update private.characters set validation_status = 'submitted' where id = 'c0100000-0000-4000-8000-000000000007'$$,
  '42501', null, 'failure to queue aborts the originating write'
);
select is((select validation_status::text from private.characters where id = 'c0100000-0000-4000-8000-000000000007'),
  'draft', 'the sheet stays in its previous state after a queue error');
select is((select count(*) from private.character_events), 0::bigint, 'no partial event survives a queue error');
-- Restore the fixture grant without rolling back the TAP assertions.
grant insert on private.discord_notification_delivery to hu_notification_writer;
release savepoint failed_queue;

update private.characters set validation_status = 'submitted' where id = 'c0100000-0000-4000-8000-000000000007';
update private.characters set validation_status = 'submitted' where id = 'c0100000-0000-4000-8000-000000000007';
select is((select count(*) from private.character_events), 1::bigint, 'no duplicate for an unchanged submission status');
update private.characters set validation_status = 'draft' where id = 'c0100000-0000-4000-8000-000000000007';
update private.characters set validation_status = 'submitted' where id = 'c0100000-0000-4000-8000-000000000007';
select is((select count(*) from private.character_events), 2::bigint, 'a different submission revision yields a new event');

create temp table first_page as select pg_temp.inbox(1, 'list', 1)->'data' as page;
create temp view page_cursor as select (page->>'nextCursor')::uuid as id from first_page;
select isnt((select id from page_cursor), null::uuid, 'a truncated page returns a cursor');
select is(pg_temp.inbox(1, 'list', 1, (select id from page_cursor))#>>'{data,nextCursor}', null, 'last page has no cursor');
select isnt(pg_temp.inbox(1, 'list', 1, (select id from page_cursor))#>>'{data,items,0,id}',
  (select id::text from page_cursor), 'the next page excludes the cursor');
select is(pg_temp.inbox(1, 'list', 51)->>'status', 'invalid_notification_request', 'page size is capped');
select is(pg_temp.inbox(2, 'list', 1, (select id from page_cursor))->>'status', 'invalid_notification_request', 'foreign cursors are hidden');
select is(pg_temp.inbox(2, 'mark_read', target => (select id from page_cursor))->>'status',
  'notification_not_found', 'foreign notifications cannot be marked read');
select is(pg_temp.inbox(2, 'unread_count')#>>'{data,unreadCount}', '0', 'unread counts are private');
update recette.configuration set mode = 'read_only';
select is(pg_temp.inbox(1, 'list')->>'status', 'ok', 'read-only admits reads');
select is(pg_temp.inbox(1, 'mark_read', target => (select id from page_cursor))->>'status', 'unavailable', 'read-only denies acknowledgments');
update recette.configuration set mode = 'staff';
create temp table first_receipt as select pg_temp.inbox(1, 'mark_read', target => (select id from page_cursor)) as result;
select is(pg_temp.inbox(1, 'mark_read', target => (select id from page_cursor)),
  (select result from first_receipt), 'repeated acknowledgment retains the first timestamp');
select is(pg_temp.inbox(1, 'unread_count')#>>'{data,unreadCount}', '1', 'acknowledgment removes exactly one unread notification');
delete from auth.sessions where id = 'c0100000-0000-4000-8000-000000000003';
select is(pg_temp.inbox(1, 'list')->>'status', 'unauthenticated', 'a removed Auth session cannot read');
select ok(not has_function_privilege('anon', 'public.player_notifications(text,integer,uuid,uuid)', 'EXECUTE'), 'anonymous cannot call inbox');
select ok(not has_table_privilege('authenticated', 'private.player_notifications', 'SELECT'), 'no raw notification access');
select ok(not has_function_privilege('authenticated', 'notification_dispatch.claim_discord(integer)', 'EXECUTE'), 'players cannot claim deliveries');
select ok(not has_column_privilege('hu_notification_consumer', 'private.players', 'discord_id', 'SELECT'), 'the consumer cannot query Discord IDs');

-- Test the exact consumer privilege set. No login or external sender is provisioned.
grant hu_notification_consumer to postgres with inherit false, set true;
grant usage on schema extensions to hu_notification_consumer;
create temp table leases (
  event_id uuid, discord_id text, lease_token uuid, attempt integer, lease_expires_at timestamptz
);
grant select, insert on leases to hu_notification_consumer;
update recette.configuration set mode = 'read_only';
set local role hu_notification_consumer;
select is((select count(*) from notification_dispatch.claim_discord()), 0::bigint, 'delivery pauses in read-only mode');
reset role;
update recette.configuration set mode = 'staff';
delete from recette.allowed_users where user_id = 'c0100000-0000-4000-8000-000000000001';
set local role hu_notification_consumer;
select is((select count(*) from notification_dispatch.claim_discord()), 0::bigint, 'delivery skips a revoked recipient');
reset role;
insert into recette.allowed_users values ('c0100000-0000-4000-8000-000000000001');
set local role hu_notification_consumer;
insert into leases select * from notification_dispatch.claim_discord(1);
select is((select attempt from leases), 1, 'claim starts attempt one');
select is((select discord_id from leases), '990100000000000001', 'snowflake stays text');
insert into leases select * from notification_dispatch.claim_discord(1);
select is((select count(distinct event_id) from leases), 2::bigint, 'a second claim gets distinct work');
select is((select count(*) from notification_dispatch.claim_discord()), 0::bigint, 'active leases cannot be reclaimed');
select ok((select notification_dispatch.finish_discord(event_id, lease_token, 'rate_limited', 900)
  from leases where event_id = (select min(event_id::text)::uuid from leases)), 'rate-limit delay accepted');
select ok(not (select notification_dispatch.finish_discord(event_id, lease_token, 'sent')
  from leases where event_id = (select min(event_id::text)::uuid from leases)), 'stale lease cannot complete a rescheduled job');
reset role;
select ok((select q.available_at > clock_timestamp() + interval '14 minutes'
  from private.discord_notification_delivery q where q.last_outcome = 'rate_limited'), 'honors the Discord rate-limit delay');
update private.discord_notification_delivery set available_at = now() - interval '1 second';
truncate leases;
set local role hu_notification_consumer;
insert into leases select * from notification_dispatch.claim_discord();
select is((select count(*) from leases where attempt = 2), 2::bigint, 'expired and retriable work gets a new attempt');
select ok(bool_and(notification_dispatch.finish_discord(event_id, lease_token, 'sent')), 'successful acknowledgments are accepted') from leases;
reset role;
select is((select count(*) from private.discord_notification_delivery where delivered_at is not null), 2::bigint, 'sent work is complete');
update private.discord_notification_delivery set attempts = 8, delivered_at = null,
  available_at = now() - interval '1 second';
set local role hu_notification_consumer;
select is((select count(*) from notification_dispatch.claim_discord()), 0::bigint, 'attempt limit prevents redelivery');
reset role;
select is((select count(*) from private.discord_notification_delivery where last_outcome = 'lease_expired' and failed_at is not null),
  2::bigint, 'exhausted work is terminal and visible to operators');

select * from finish();
rollback;
