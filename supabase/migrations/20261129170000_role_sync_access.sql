grant create on schema role_sync to hu_role_sync_reader;
set local role hu_role_sync_reader;

create or replace function role_sync.keys(player uuid) returns text[]
language sql stable set search_path = ''
begin atomic
  select array_prepend(
    case when count(*) > 0 then 'access:pass_rp' else 'access:no_sheet' end,
    coalesce(array_agg(distinct k.key order by k.key), array[]::text[])
  )
  from private.characters c
  left join public.houses h on h.id = c.house_id and c.kind = 'student'
  cross join lateral (values ('rp:' || c.kind::text), ('house:' || h.slug)) k(key)
  where c.player_id = player and k.key is not null
    and c.validation_status = 'approved' and c.use_status = 'active' and c.archived_at is null;
end;

reset role;
revoke create on schema role_sync from hu_role_sync_reader;
