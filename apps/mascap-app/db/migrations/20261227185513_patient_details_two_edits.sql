-- =============================================================================
-- 20261227185513_patient_details_two_edits.sql
--
-- What this is: a patient's name, date of birth and sex can be edited 2 times
-- after registering, then never again. Each edit keeps what changed: how it
-- was before, how it is now, who did it and when.
--
-- Why: Anthony, 2026-12-27 (request 373): "you cannot [edit] more than twice
-- after the first registration, and then the log should keep... this was the
-- first name that person you registered with and date of birth and everything,
-- this was what changed. So only the lines that changed will show on the log."
-- It replaces the 1 hour of request 358 for these details.
--
-- Rules:
--   - The limit is in the database, so no screen and no old copy of the app
--     can go round it. It holds for everybody, an admin too.
--   - One save is one edit, whether it changes one of the three or all.
--   - Filling in a date of birth or sex that was empty (an old file) is not an
--     edit. Naming a baby with Add name is not an edit either, and a baby still
--     waiting for that name cannot be renamed any other way.
--   - A detail that is filled in is never emptied again.
--   - Who may edit stays as it was: whoever may register a patient.
--   - The phone number stays as it was: 1 hour, then a new one is added.
--   - The log is read by the Front Desk and by anybody with admin access. The
--     old names are here and never in the activity log.
--
-- Never: write to, change or empty the log from the app.
-- =============================================================================


-- ===== 1. The log ============================================================
create table public.patient_details_edits (
  id          bigint generated always as identity primary key,
  patient_id  bigint not null references public.patients (id),
  -- 1 or 2. The two rules below make a third edit impossible.
  edit_no     smallint not null check (edit_no in (1, 2)),
  -- Only what changed: {"full_name": "Ada Obi"}.
  was         jsonb not null,
  became      jsonb not null,
  edited_by   uuid not null references public.staff (id),
  edited_at   timestamptz not null default now(),
  unique (patient_id, edit_no)
);

-- Nobody reads or writes the table directly: only the functions below do.
revoke all on public.patient_details_edits from public, anon, authenticated;
alter table public.patient_details_edits enable row level security;
create index patient_details_edits_by_idx on public.patient_details_edits (edited_by);


-- ===== 2. Two edits, and each one kept =======================================
create function private.keep_patient_edit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  was    jsonb := '{}'::jsonb;
  became jsonb := '{}'::jsonb;
  done   integer;
begin
  -- A filled in detail is never emptied, or it could be filled in again
  -- without being counted. The same for a named baby put back to "Baby of".
  if (old.date_of_birth is not null and new.date_of_birth is null)
     or (old.sex is not null and new.sex is null)
     or (old.full_name not like 'Baby of %' and new.full_name like 'Baby of %'
         and exists (select 1 from public.births b where b.baby_id = old.id)) then
    raise exception 'details locked: cannot be emptied' using errcode = '42501';
  end if;

  if new.full_name is distinct from old.full_name then
    was    := was    || jsonb_build_object('full_name', old.full_name);
    became := became || jsonb_build_object('full_name', new.full_name);
  end if;
  if old.date_of_birth is not null and new.date_of_birth is distinct from old.date_of_birth then
    was    := was    || jsonb_build_object('date_of_birth', old.date_of_birth);
    became := became || jsonb_build_object('date_of_birth', new.date_of_birth);
  end if;
  if old.sex is not null and new.sex is distinct from old.sex then
    was    := was    || jsonb_build_object('sex', old.sex);
    became := became || jsonb_build_object('sex', new.sex);
  end if;
  if was = '{}'::jsonb then
    return new;
  end if;

  -- The patient's own row is already held here, so two saves at once wait for
  -- each other, and the second one counts the first.
  select count(*) into done from public.patient_details_edits e where e.patient_id = old.id;
  if done >= 2 then
    raise exception 'details locked: edits used' using errcode = '42501';
  end if;
  insert into public.patient_details_edits (patient_id, edit_no, was, became, edited_by)
  values (old.id, done + 1, was, became, (select auth.uid()));
  return new;
end;
$$;

revoke execute on function private.keep_patient_edit() from public, anon, authenticated;

-- Only for a signed in person's own change. The system's own functions (Add
-- name) run as their owner and are not counted.
create trigger patients_keep_edit before update on public.patients
  for each row when (current_user = 'authenticated')
  execute function private.keep_patient_edit();


-- ===== 3. The 1 hour lock keeps the phone number only ========================
-- The same function as 20261222112841, without the hour on the name and the
-- date of birth.
create or replace function private.lock_patient_details()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  -- True when a signed in person writes to the table from the app. The
  -- system's own functions run as their owner, not as this role.
  from_the_app boolean := current_user = 'authenticated';
begin
  if tg_op = 'INSERT' then
    -- The hour starts now, whatever the app says. (created_at itself is
    -- already set by private.guard_void_and_time.)
    if from_the_app then
      new.name_saved_at := null;
      new.birth_saved_at := null;
    end if;
    return new;
  end if;

  if from_the_app then
    -- A baby born here gets its name with Add name, which also makes the family.
    if new.full_name is distinct from old.full_name
       and (select private.baby_name_start(old.id)) is not null then
      raise exception 'details locked: baby' using errcode = '42501';
    end if;
    if old.phone is not null and new.phone is distinct from old.phone
       and now() >= old.created_at + interval '1 hour' then
      raise exception 'details locked: phone' using errcode = '42501';
    end if;
  end if;

  -- An empty date of birth filled in, or a baby named: their own hour.
  if old.date_of_birth is null and new.date_of_birth is not null then
    new.birth_saved_at := now();
  end if;
  if not from_the_app and old.full_name like 'Baby of %'
     and new.full_name is distinct from old.full_name then
    new.name_saved_at := now();
  end if;
  return new;
end;
$$;


-- ===== 4. Read the log =======================================================
-- What the patient was registered with, each edit, and how many are left.
create function private.patient_details_log(patient bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  person public.patients;
  first_was jsonb;
begin
  if not ((select private.has_permission('patients'))
          and ((select private.is_front_desk()) or (select private.is_admin()))) then
    return null;
  end if;
  select * into person from public.patients p where p.id = patient and p.voided_at is null;
  if person.id is null then
    return null;
  end if;

  -- The first value of each detail: what the earliest edit of it says it was,
  -- or what it is today when it was never edited.
  first_was := jsonb_build_object(
      'full_name', person.full_name, 'date_of_birth', person.date_of_birth, 'sex', person.sex)
    || coalesce((select e.was from public.patient_details_edits e
                 where e.patient_id = patient and e.edit_no = 2), '{}'::jsonb)
    || coalesce((select e.was from public.patient_details_edits e
                 where e.patient_id = patient and e.edit_no = 1), '{}'::jsonb);

  return jsonb_build_object(
    'registered_at', person.created_at,
    'registered_by', (select s.full_name from public.staff s where s.id = person.created_by),
    'registered_with', first_was,
    'edits', coalesce((
      select jsonb_agg(jsonb_build_object(
        'edit_no', e.edit_no, 'was', e.was, 'became', e.became,
        'edited_at', e.edited_at, 'edited_by', s.full_name) order by e.edit_no)
      from public.patient_details_edits e join public.staff s on s.id = e.edited_by
      where e.patient_id = patient), '[]'::jsonb));
end;
$$;

revoke execute on function private.patient_details_log(bigint) from public, anon;
grant  execute on function private.patient_details_log(bigint) to authenticated;

create function public.patient_details_log(patient bigint)
returns jsonb language sql stable security invoker set search_path = ''
as $$ select private.patient_details_log(patient); $$;

revoke execute on function public.patient_details_log(bigint) from public, anon;
grant  execute on function public.patient_details_log(bigint) to authenticated;


-- ===== 5. The admin's download includes the log ==============================
CREATE OR REPLACE FUNCTION private.export_everything(pin text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  me uuid := (select auth.uid());
  pin_answer text;
  answer jsonb := '{}'::jsonb;
  one_table text;
  rows jsonb;
begin
  if not (select private.is_admin()) then
    raise exception 'Only an admin downloads the data' using errcode = '42501';
  end if;
  pin_answer := private.check_my_pin(pin);
  if pin_answer <> 'ok' then
    return jsonb_build_object('pin', pin_answer);
  end if;

  -- The hospital's own tables, one by one. Staff is done on its own below.
  foreach one_table in array array[
    'patients', 'families', 'rooms', 'queue_entries', 'medical_profiles',
    'allergies', 'conditions', 'vital_signs', 'vital_extras', 'nursing_notes',
    'consultation_notes', 'patient_medications', 'medications_given',
    'medication_status_log', 'antenatal_bookings', 'antenatal_tests',
    'antenatal_visits', 'previous_pregnancies', 'operation_consents',
    'lab_requests', 'lab_results', 'prescriptions', 'prescription_items',
    'payments', 'payment_lines', 'patient_files', 'medicine_list',
    'stock_moves', 'price_list', 'record_emails',
    -- Added 2026-12-17 (request 342): the records built since.
    'admissions', 'bills', 'bill_lines', 'chart_dispenses', 'debt_writeoffs',
    'pregnancies', 'births', 'vaccine_visits', 'vaccinations', 'media_consents',
    'patient_messages', 'message_queue', 'message_stops', 'staff_shifts',
    'website_links', 'website_words',
    -- Added 2026-12-22 (request 358).
    'patient_phones',
    -- Added 2026-12-23 (request 365).
    'bill_edits',
    -- Added 2026-12-27 (request 373).
    'patient_details_edits'
  ] loop
    execute format('select coalesce(jsonb_agg(to_jsonb(t)), ''[]''::jsonb) from public.%I t', one_table)
    into rows;
    answer := answer || jsonb_build_object(one_table, rows);
  end loop;

  -- Staff, without the PIN or anything secret.
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', id, 'full_name', full_name, 'email', email, 'role', role,
    'is_active', is_active, 'created_at', created_at
  )), '[]'::jsonb) into rows from public.staff;
  answer := answer || jsonb_build_object('staff', rows);

  insert into public.activity_log (actor_id, action, table_name, record_id)
  values (me, 'export', 'all_tables', to_char(now(), 'YYYY-MM-DD"T"HH24:MI:SS'));

  return jsonb_build_object('pin', 'ok', 'tables', answer);
end;
$$;
