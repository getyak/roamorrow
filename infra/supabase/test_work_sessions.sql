\set ON_ERROR_STOP on
begin;
do $$ begin
  if current_database() <> 'roamorrow_geo_test' then raise exception 'isolated test database required'; end if;
end $$;

insert into auth.users (id) values
  ('00000000-0000-0000-0000-000000000001'),
  ('00000000-0000-0000-0000-000000000002');
insert into public.places (id, canonical_name, location)
values ('00000000-0000-0000-0000-000000000003', 'Fixture',
        'SRID=4326;POINT(98.9853 18.7883)'::extensions.geography);
insert into public.work_sessions (user_id, experience_id, place_id, planned_task_kind,
                                  started_at, ended_at, outcome, idempotency_key)
select id, 'exp-test', '00000000-0000-0000-0000-000000000003', 'focus',
       now(), now(), 'completed', 'same-key-per-owner'
from auth.users;

set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
do $$ begin
  assert (select count(*) from public.work_sessions) = 1, 'authenticated user sees exactly their own session';
  assert (select user_id from public.work_sessions) = auth.uid(), 'other owner hidden';
  assert not has_table_privilege('public.work_sessions', 'INSERT'), 'direct user insert denied';
  assert not has_table_privilege('public.work_sessions', 'UPDATE'), 'direct user update denied';
  assert not has_table_privilege('public.work_sessions', 'DELETE'), 'direct user deletion denied';
end $$;
reset role;

set local role anon;
do $$ begin
  assert not has_table_privilege('public.work_sessions', 'SELECT'), 'anonymous access denied';
end $$;
reset role;

delete from auth.users where id = '00000000-0000-0000-0000-000000000001';
do $$ begin
  assert (select count(*) from public.work_sessions) = 1, 'owner deletion cascades to their work sessions';
end $$;
rollback;
