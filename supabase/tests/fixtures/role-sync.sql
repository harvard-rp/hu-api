insert into private.players (id,discord_id) values
  ('a010b000-0000-4000-8000-000000000001','990100000000000001'),
  ('a010b000-0000-4000-8000-000000000002','990100000000000002');
insert into private.staff_actors(player_id) values ('a010b000-0000-4000-8000-000000000002');

insert into private.characters(id,player_id,kind,use_status)
select format('a010b000-0000-4000-8000-%s', lpad(i::text,12,'0'))::uuid,
  'a010b000-0000-4000-8000-000000000001',
  case i when 10 then 'student' when 11 then 'student' when 12 then 'teacher'
    when 13 then 'staff_member' else 'citizen' end::private.character_kind,
  case when i=15 then 'suspended' else 'active' end::private.character_use_status
from generate_series(10,17) i;

insert into private.character_reviews(character_id,player_id,reviewer_id,decision,assigned_house_id,archived_character)
select c.id,c.player_id,'a010b000-0000-4000-8000-000000000002',
  case when right(c.id::text,2)='16' then 'rejected' else 'approved' end::private.validation_status,
  case right(c.id::text,2) when '10' then '10000000-0000-4000-8000-000000000001'::uuid
    when '11' then '10000000-0000-4000-8000-000000000002'::uuid end,
  right(c.id::text,2)='16'
from private.characters c where c.id::text like 'a010b000%' and right(c.id::text,2)<>'17';

update private.characters c set validation_status=r.decision,current_review_id=r.id,
  house_id=r.assigned_house_id,house_review_id=case when r.assigned_house_id is not null then r.id end,
  archived_at=case when r.archived_character then now() end,
  refusal_count=case when r.archived_character then 3 else 0 end
from private.character_reviews r where r.character_id=c.id and c.id::text like 'a010b000%';
