-- =============================================================================
-- 20261222112841_patient_details_lock.sql
--
-- What this is: a patient's name, date of birth and phone number can be
-- corrected for 1 hour after they are saved, then never again. A new phone
-- number is added beside the old one, and may become the main one.
--
-- Why: Anthony, 2026-12-22 (request 358): "after they have saved the
-- patient's file... if there's a mistake when registering the patient, they
-- can correct it within 30 minutes, or you can make it 1 hour... after that,
-- that detail like name, date of birth, phone number cannot be edited... you
-- can add a phone number and make the new phone number the primary number. So
-- when messages are being sent, it will be sent to the primary number."
--
-- Rules:
--   - The lock is in the database, so no screen and no old copy of the app
--     can go round it. The hour is measured by the database's clock.
--   - A detail that was left empty (an old file) can still be filled in once.
--     A date of birth filled in late gets its own hour.
--   - A baby named with Add name gets an hour for the name from that moment.
--   - The system's own functions (Add name, the family file) still work: they
--     do not run as the signed in person.
--   - patients.phone stays the main number, so every message already goes to
--     the right place. patient_phones keeps every number that was added or
--     replaced, and who added it.
--   - A patient who stopped messages stays stopped when their number changes.
--   - Everything else on the card is edited as before.
--
-- Never: delete a number; let anybody but the Front Desk add one or choose
-- the main one.
-- =============================================================================


-- ===== 1. When the name and the date of birth were saved =====================
-- Empty means at registration (created_at). Set only by the trigger below.
alter table public.patients
  add column name_saved_at  timestamptz,
  add column birth_saved_at timestamptz;


-- ===== 2. The lock ===========================================================
create function private.lock_patient_details()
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
    if new.full_name is distinct from old.full_name
       and now() >= coalesce(old.name_saved_at, old.created_at) + interval '1 hour' then
      raise exception 'details locked: name' using errcode = '42501';
    end if;
    if old.date_of_birth is not null and new.date_of_birth is distinct from old.date_of_birth
       and now() >= coalesce(old.birth_saved_at, old.created_at) + interval '1 hour' then
      raise exception 'details locked: date of birth' using errcode = '42501';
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

revoke execute on function private.lock_patient_details() from public, anon, authenticated;

create trigger patients_details_lock before insert or update on public.patients
  for each row execute function private.lock_patient_details();


-- ===== 3. The patient's other numbers ========================================
create table public.patient_phones (
  id          bigint generated always as identity primary key,
  patient_id  bigint not null references public.patients (id),
  phone       text not null check (phone ~ '^0[0-9]{10}$'),
  added_by    uuid not null references public.staff (id),
  added_at    timestamptz not null default now(),
  unique (patient_id, phone)
);

revoke all on public.patient_phones from anon, authenticated;
alter table public.patient_phones enable row level security;
create index patient_phones_phone_idx    on public.patient_phones (phone);
create index patient_phones_added_by_idx on public.patient_phones (added_by);

-- Whoever may see the patient's card may see the numbers. Nobody writes to
-- the table directly: only the function below does.
grant select on public.patient_phones to authenticated;
create policy patient_phones_read on public.patient_phones
  for select to authenticated
  using ((select private.has_permission('patients')));

create trigger patient_phones_activity after insert on public.patient_phones
  for each row execute function private.write_activity();


-- ===== 4. Add a number, or make one the main number ==========================
-- Answers: main (it is now the main number), added (kept beside the main
-- one), already (nothing to change), bad_phone, no_patient.
create function private.add_patient_phone(patient bigint, new_phone text, make_main boolean)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  me     uuid := (select auth.uid());
  clean  text := private.phone_local(new_phone);
  person public.patients;
  kept   bigint;
begin
  if not ((select private.has_permission('patients')) and (select private.is_front_desk())) then
    raise exception 'Only the Front Desk can do this' using errcode = '42501';
  end if;
  if clean is null then
    return 'bad_phone';
  end if;

  -- The lock: two taps at once wait here, and the second finds it done.
  select * into person from public.patients
  where id = patient and voided_at is null for update;
  if person.id is null then
    return 'no_patient';
  end if;
  if person.phone = clean then
    return 'already';
  end if;

  if person.phone is not null and not coalesce(make_main, false) then
    insert into public.patient_phones (patient_id, phone, added_by)
    values (patient, clean, me)
    on conflict (patient_id, phone) do nothing
    returning id into kept;
    return case when kept is null then 'already' else 'added' end;
  end if;

  -- The new main number. The old one is kept beside it.
  insert into public.patient_phones (patient_id, phone, added_by)
  select patient, one, me from unnest(array[person.phone, clean]) as one
  where one is not null
  on conflict (patient_id, phone) do nothing;

  -- They asked us to stop: the new number is stopped too.
  insert into public.message_stops (phone, stopped, how, changed_by, changed_at)
  select clean, true, how, me, now() from public.message_stops
  where phone = person.phone and stopped
  on conflict (phone) do nothing;

  update public.patients set phone = clean where id = patient;
  return 'main';
end;
$$;

revoke execute on function private.add_patient_phone(bigint, text, boolean) from public, anon;
grant  execute on function private.add_patient_phone(bigint, text, boolean) to authenticated;

create function public.add_patient_phone(patient bigint, new_phone text, make_main boolean)
returns text language sql security invoker set search_path = ''
as $$ select private.add_patient_phone(patient, new_phone, make_main); $$;

revoke execute on function public.add_patient_phone(bigint, text, boolean) from public, anon;
grant  execute on function public.add_patient_phone(bigint, text, boolean) to authenticated;


-- ===== 5. A message from any of the patient's numbers is still theirs ========
-- The same functions as before; they now look at the other numbers too.

create or replace function private.patient_of_phone(given text)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
  select case when count(*) = 1 then min(p.id) end
  from public.patients p
  where p.voided_at is null
    and (p.phone = given
         or exists (select 1 from public.patient_phones pp
                    where pp.patient_id = p.id and pp.phone = given));
$$;

create or replace function private.messages_inbox()
returns table (phone text, names text, last_words text, last_button text, last_at timestamptz,
               last_direction text, unread bigint, can_answer boolean, stopped boolean)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (select private.is_admin()) then
    raise exception 'Only the admin can read patients'' messages' using errcode = '42501';
  end if;
  return query
  select m.phone,
    (select string_agg(p.full_name, ', ' order by p.full_name) from public.patients p
      where p.voided_at is null
        and (p.phone = m.phone
             or exists (select 1 from public.patient_phones pp
                        where pp.patient_id = p.id and pp.phone = m.phone))),
    last_one.body, last_one.button, last_one.created_at, last_one.direction,
    count(*) filter (where m.direction = 'in' and m.read_at is null),
    max(m.created_at) filter (where m.direction = 'in' and m.channel = 'whatsapp') > now() - interval '24 hours',
    private.phone_stopped(m.phone)
  from public.patient_messages m
  cross join lateral (
    select body, button, created_at, direction from public.patient_messages l
    where l.phone = m.phone order by l.created_at desc, l.id desc limit 1
  ) last_one
  group by m.phone, last_one.body, last_one.button, last_one.created_at, last_one.direction
  having count(*) filter (where m.direction = 'in') > 0
  order by last_one.created_at desc
  limit 200;
end;
$$;


-- ===== 6. Download our data carries the new table ============================
-- The same function as 20261217112452, with patient_phones in the list.

create or replace function private.export_everything(pin text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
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
    'patient_phones'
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
