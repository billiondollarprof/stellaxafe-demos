-- =============================================================================
-- 20261209133640_lab_boxes_later.sql
--
-- What this is: a test with several boxes inside it (a Full Blood Count with
-- its PCV box) can be sent a few boxes at a time. The Lab sends the boxes
-- ready now and says the rest come later; the test stays pending, and the
-- request stays on the Lab's list, until the rest are sent. Nothing is
-- cancelled, nothing is typed twice.
--
-- Why: Anthony, 2026-12-09 (request 309c): "The full blood count, which has
-- its own PCV box. You know, test with several numbers inside it... I think
-- that's what he wants us to fix." Today the first send marks the whole test
-- as done, so the rest can only go in by cancelling it with a reason.
--
-- Rules:
--   - lab_results.boxes_left: true when the Lab sent part of a test and said
--     the rest come later. False for every result before this change, and
--     always false for a walk in result.
--   - A test is done when it has a result with no boxes left. A request is
--     complete only when every test is done.
--   - record_lab_results takes the rest of a test with boxes left; a done
--     test is still never sent twice, and the same words twice are a double
--     tap.
--
-- Never: close a request while a test on it still has boxes to come.
-- =============================================================================


-- ===== 1. Boxes still to come =====
alter table public.lab_results add column boxes_left boolean not null default false;


-- ===== 2. Does every test on this request have its whole result? =====
-- The same as 20261124172347, but a result with boxes left does not count.
create or replace function private.lab_request_all_resulted(request bigint)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select not exists (
    select 1
    from public.lab_requests r, unnest(r.tests) as asked(test)
    where r.id = request
      and not exists (
        select 1 from public.lab_results res
        where res.request_id = r.id and res.voided_at is null
          and not res.boxes_left
          and lower(trim(res.test)) = lower(trim(asked.test))
      )
  );
$$;


-- ===== 3. Send results: the rest of a test with boxes left too =====
-- The same as 20261124172347, but a test with boxes left takes the rest,
-- and each item can say boxes_left: true.
create or replace function private.record_lab_results(request bigint, patient bigint, items jsonb)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  wanted public.lab_requests;
  for_patient bigint := patient;
  item jsonb;
  saved integer := 0;
begin
  if not (select private.has_permission('lab')) then
    raise exception 'Only the Laboratory can record results' using errcode = '42501';
  end if;
  if jsonb_typeof(items) <> 'array' or jsonb_array_length(items) not between 1 and 20 then
    raise exception 'Type between 1 and 20 results' using errcode = '22023';
  end if;

  if request is not null then
    -- Locked: two sends at the same moment wait for each other.
    select * into wanted from public.lab_requests where id = request for update;
    if not found then
      raise exception 'No such lab request' using errcode = '22023';
    end if;
    if wanted.status = 'completed' then
      return 'already_done';
    end if;
    -- Not paid yet is no reason to wait (request 232).
    if wanted.status = 'voided' then
      raise exception 'This request was cancelled' using errcode = '22023';
    end if;
    -- Each result is for a test on the request.
    if exists (
      select 1 from jsonb_array_elements(items) given
      where not (lower(trim(coalesce(given ->> 'test', ''))) = any (
                   select lower(trim(asked)) from unnest(wanted.tests) asked))
    ) then
      raise exception 'A result is for a test on the request' using errcode = '22023';
    end if;
    -- At least one test with a result or a file (request 240h: the ones
    -- ready now; the rest stay pending).
    if not exists (
      select 1 from jsonb_array_elements(items) given
      where length(trim(coalesce(given ->> 'result', ''))) > 0 or given ->> 'file_key' is not null
    ) then
      return 'missing_tests';
    end if;
    for_patient := wanted.patient_id;
  else
    if not exists (select 1 from public.patients where id = for_patient and voided_at is null) then
      raise exception 'No such patient' using errcode = '22023';
    end if;
    -- A walk in result typed twice within 30 seconds is a double tap.
    perform pg_advisory_xact_lock(hashtext('lab-walkin:' || (select auth.uid())::text || ':' || for_patient::text));
    if exists (
      select 1 from public.lab_results
      where recorded_by = (select auth.uid())
        and patient_id = for_patient
        and request_id is null
        and recorded_at > now() - interval '30 seconds'
    ) then
      return 'already_done';
    end if;
  end if;

  for item in select value from jsonb_array_elements(items) loop
    -- A test left empty is still pending; a finished test is not saved
    -- twice (corrections go through add_lab_result). A test with boxes
    -- still to come takes the rest, but never the same words twice (a
    -- double tap).
    if request is not null and (
         (length(trim(coalesce(item ->> 'result', ''))) = 0 and item ->> 'file_key' is null)
         or exists (select 1 from public.lab_results res
                    where res.request_id = request and res.voided_at is null
                      and lower(trim(res.test)) = lower(trim(item ->> 'test'))
                      and (not res.boxes_left or res.result = trim(item ->> 'result')))) then
      continue;
    end if;
    insert into public.lab_results (patient_id, request_id, test, result, file_key, file_name, file_type, file_size, boxes_left)
    values (
      for_patient, request,
      trim(item ->> 'test'), trim(item ->> 'result'),
      item ->> 'file_key', item ->> 'file_name', item ->> 'file_type',
      (item ->> 'file_size')::integer,
      -- Only on a request: a walk in result is always whole.
      request is not null and coalesce(item -> 'boxes_left' = 'true'::jsonb, false)
    );
    saved := saved + 1;
  end loop;

  if request is not null then
    if saved = 0 then
      return 'already_done';
    end if;
    -- Sent now: the doctor is told again (one update, so the alert knows
    -- whether this send completed the request).
    if private.lab_request_all_resulted(request) then
      update public.lab_requests
      set results_at = clock_timestamp(), result_seen_at = null,
          status = 'completed', completed_at = now(), completed_by = (select auth.uid())
      where id = request;
    else
      update public.lab_requests
      set results_at = clock_timestamp(), result_seen_at = null
      where id = request;
    end if;
  end if;
  return 'saved';
end;
$$;
