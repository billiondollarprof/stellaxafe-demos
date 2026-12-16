-- =============================================================================
-- 20261215013615_births_and_vaccines.sql: due dates, births, the baby's
-- vaccines, and the messages that bring the baby back (request 323).
--
-- Why: Anthony, 2026-12-15: "the app is supposed to ask for the month that
-- they are in... so that the app will start tracking when the person is
-- supposed to give birth... a button at the top to record the childbirth...
-- a notification coming on the midwife screen... another section of
-- antenatal patients who are due for birth... the system records the first
-- immunization given to the child. From the first immunization given to the
-- child, the system starts tracking the rest... even if the parents have
-- been discharged, the system starts sending... a vaccination message for
-- the mother to come back for their child vaccination." And on lab results:
-- "Result is ready only goes to a patient who is not in the hospital and
-- whose result got ready the next day... If your result got ready the same
-- day, then it is left for the lab scientist to click the button."
-- His yes to the design and under the Data Protection Act: 2026-12-15.
--
-- What it adds:
--   1. pregnancies: one row per pregnancy, with the due date worked out from
--      how far gone she is at antenatal registration: months, and weeks and
--      days when she knows them (request 324).
--   2. births: one row per baby born, with the time if known. Each baby gets
--      its own file at once, with the mother's phone.
--   3. vaccine_visits: the schedule (at birth, 6, 10, 14 weeks, 6 and 9
--      months, 15 months), pre-filled. The admin adds and removes vaccines;
--      a vaccine the nurse gives that is not on the list joins it.
--   4. vaccinations: each visit's vaccines given to a baby.
--   Ending a pregnancy another way needs no reason (Anthony, 2026-12-15:
--   "just say pregnancy ended another way, no explanation").
--   5. The functions the screens use, each checked in the database.
--   6. 3 new messages, switched off: vaccines due tomorrow, vaccines missed,
--      lab results ready. Who is due each day now includes them.
--   7. The lab scientist's "Tell the patient" for a result ready the same day.
--
-- Never: send a message about a baby before the first vaccine is recorded;
-- send "results ready" to a patient who is in the hospital; let anyone but
-- medical staff who opened the mother's or baby's record write a birth or a
-- vaccine. No message carries a result, a vaccine name or a diagnosis.
-- =============================================================================


-- ===== 1. Pregnancies =======================================================
-- gone_months, gone_weeks, gone_days: how far gone at antenatal registration.
-- Months always; weeks and days when she knows them.
-- due_on: worked out from it (40 weeks in all), and correctable.
-- state: expecting, delivered (a birth is recorded), or ended another way.

create table public.pregnancies (
  id                 bigint generated always as identity primary key,
  mother_id          bigint not null references public.patients (id),
  gone_months        smallint not null check (gone_months between 0 and 9),
  gone_weeks         smallint not null default 0 check (gone_weeks between 0 and 4),
  gone_days          smallint not null default 0 check (gone_days between 0 and 6),
  due_on             date not null,
  state              text not null default 'expecting'
                     check (state in ('expecting', 'delivered', 'ended')),
  ended_on           date,
  created_by         uuid not null default auth.uid() references public.staff (id),
  created_at         timestamptz not null default now(),
  updated_by         uuid references public.staff (id),
  updated_at         timestamptz,
  constraint finished_has_day check ((state = 'expecting') = (ended_on is null))
);

-- Only one pregnancy is expected at a time for each mother.
create unique index pregnancies_one_expecting on public.pregnancies (mother_id) where state = 'expecting';
create index pregnancies_due_idx on public.pregnancies (due_on) where state = 'expecting';

revoke all on public.pregnancies from anon, authenticated;
alter table public.pregnancies enable row level security;
create policy no_direct_use on public.pregnancies
  for all to anon, authenticated using (false) with check (false);


-- ===== 2. Births ============================================================
-- One row per baby born alive (Anthony, 2026-12-15: "born alive should be
-- the one to take all those records"). Anything else is "Pregnancy ended
-- another way", with no records of the child. baby_id is the baby's own file.

create table public.births (
  id            bigint generated always as identity primary key,
  pregnancy_id  bigint not null references public.pregnancies (id),
  mother_id     bigint not null references public.patients (id),
  baby_id       bigint not null unique references public.patients (id),
  born_on       date not null,
  born_time     time,
  sex           public.patient_sex not null,
  weight_kg     numeric(3,2) check (weight_kg between 0.3 and 7),
  recorded_by   uuid not null default auth.uid() references public.staff (id),
  recorded_at   timestamptz not null default now()
);

create index births_pregnancy_idx on public.births (pregnancy_id);
create index births_mother_idx on public.births (mother_id);

revoke all on public.births from anon, authenticated;
alter table public.births enable row level security;
create policy no_direct_use on public.births
  for all to anon, authenticated using (false) with check (false);


-- ===== 3. The vaccine schedule ==============================================
-- From published summaries of Nigeria's programme; the hospital's nurses
-- check it against their card, and the admin can change the vaccines in each
-- visit. age_days: the baby's age when the visit is due.

create table public.vaccine_visits (
  key        text primary key,
  title      text not null,
  age_days   integer not null check (age_days between 0 and 1100),
  vaccines   text[] not null check (cardinality(vaccines) between 1 and 12),
  sort       smallint not null,
  changed_by uuid references public.staff (id),
  changed_at timestamptz
);

revoke all on public.vaccine_visits from anon, authenticated;
alter table public.vaccine_visits enable row level security;
grant select on public.vaccine_visits to authenticated;
create policy vaccine_visits_read on public.vaccine_visits
  for select to authenticated using ((select private.is_active_staff()));

insert into public.vaccine_visits (key, title, age_days, vaccines, sort) values
  ('birth',     'At birth',  0,   array['BCG', 'Oral polio 0', 'Hepatitis B 0'], 1),
  ('weeks_6',   '6 weeks',   42,  array['Pentavalent 1', 'Oral polio 1', 'Pneumococcal 1', 'Rotavirus 1'], 2),
  ('weeks_10',  '10 weeks',  70,  array['Pentavalent 2', 'Oral polio 2', 'Pneumococcal 2', 'Rotavirus 2'], 3),
  ('weeks_14',  '14 weeks',  98,  array['Pentavalent 3', 'Oral polio 3', 'Pneumococcal 3', 'Injected polio'], 4),
  ('months_6',  '6 months',  183, array['Vitamin A'], 5),
  ('months_9',  '9 months',  274, array['Measles 1', 'Yellow fever', 'Meningitis A'], 6),
  ('months_15', '15 months', 457, array['Measles 2'], 7);


-- ===== 4. Vaccines given ====================================================
-- One row per visit given to a baby, with the vaccines ticked. A wrong row is
-- voided with a reason, never deleted.

create table public.vaccinations (
  id           bigint generated always as identity primary key,
  baby_id      bigint not null references public.patients (id),
  visit_key    text not null references public.vaccine_visits (key),
  vaccines     text[] not null check (cardinality(vaccines) between 1 and 12),
  given_on     date not null,
  recorded_by  uuid not null default auth.uid() references public.staff (id),
  recorded_at  timestamptz not null default now(),
  voided_at    timestamptz,
  voided_by    uuid references public.staff (id),
  void_reason  text check (void_reason is null or length(void_reason) <= 200),
  constraint void_needs_reason check (voided_at is null or length(trim(void_reason)) > 0)
);

-- Each visit is recorded once for each baby (a voided one can be redone).
create unique index vaccinations_once on public.vaccinations (baby_id, visit_key) where voided_at is null;

revoke all on public.vaccinations from anon, authenticated;
alter table public.vaccinations enable row level security;
create policy no_direct_use on public.vaccinations
  for all to anon, authenticated using (false) with check (false);


-- ===== 5. Who may write: medical staff with the record open ================
-- The same rule as every record table (private.can_use_record).

create function private.check_record(patient bigint)
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not private.can_use_record(patient) then
    raise exception 'Open the patient''s record first' using errcode = '42501';
  end if;
end;
$$;

revoke execute on function private.check_record(bigint) from public, anon, authenticated;


-- ===== 6. The due date ======================================================
-- Set at antenatal registration from how far gone she is, or corrected
-- later. 9 months is counted as 280 days (40 weeks) and a month as 30.44
-- days, so 3 months and 2 weeks gone is due in 280 - 91 - 14 = 175 days.
-- Answers the pregnancy's id.

create function private.set_due_date(mother bigint, months_gone smallint,
                                     weeks_gone smallint default 0, days_gone smallint default 0)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  today date := private.lagos_today();
  due date;
  found_id bigint;
begin
  perform private.check_record(mother);
  if months_gone is null or months_gone not between 0 and 9
     or coalesce(weeks_gone, 0) not between 0 and 4 or coalesce(days_gone, 0) not between 0 and 6
     or months_gone * 30.44 + coalesce(weeks_gone, 0) * 7 + coalesce(days_gone, 0) not between 7 and 300 then
    raise exception 'Pick how far gone: months, then weeks and days if known' using errcode = '22023';
  end if;
  if not exists (select 1 from public.patients where id = mother and sex = 'female' and voided_at is null) then
    raise exception 'Only a woman''s file can have a due date' using errcode = '22023';
  end if;
  due := today + (280 - round(months_gone * 30.44) - coalesce(weeks_gone, 0) * 7 - coalesce(days_gone, 0))::integer;

  -- One lock per mother, so two taps at once make one pregnancy.
  perform pg_advisory_xact_lock(hashtext('pregnancy:' || mother::text));
  select id into found_id from public.pregnancies where mother_id = mother and state = 'expecting';
  if found_id is null then
    insert into public.pregnancies (mother_id, gone_months, gone_weeks, gone_days, due_on)
    values (mother, months_gone, coalesce(weeks_gone, 0), coalesce(days_gone, 0), due)
    returning id into found_id;
    insert into public.activity_log (actor_id, action, table_name, record_id, patient_id, changed_fields)
    values (me, 'insert', 'pregnancies', found_id::text, mother, array['due_on']);
  else
    update public.pregnancies
    set gone_months = months_gone, gone_weeks = coalesce(weeks_gone, 0), gone_days = coalesce(days_gone, 0),
        due_on = due, updated_by = me, updated_at = now()
    where id = found_id;
    insert into public.activity_log (actor_id, action, table_name, record_id, patient_id, changed_fields)
    values (me, 'update', 'pregnancies', found_id::text, mother, array['due_on']);
  end if;
  return found_id;
end;
$$;


-- ===== 7. A pregnancy that ended another way ===============================
-- No reason is asked (Anthony, 2026-12-15). The tracking stops and nothing
-- about a baby is ever sent.

create function private.end_pregnancy(pregnancy bigint)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  row_now public.pregnancies;
begin
  select * into row_now from public.pregnancies where id = pregnancy for update;
  if row_now.id is null then
    raise exception 'No such pregnancy' using errcode = '22023';
  end if;
  perform private.check_record(row_now.mother_id);
  if row_now.state <> 'expecting' then
    return 'already';
  end if;
  update public.pregnancies
  set state = 'ended', ended_on = private.lagos_today(),
      updated_by = me, updated_at = now()
  where id = pregnancy;
  insert into public.activity_log (actor_id, action, table_name, record_id, patient_id, changed_fields)
  values (me, 'update', 'pregnancies', pregnancy::text, row_now.mother_id, array['state']);
  return 'ended';
end;
$$;


-- ===== 8. Baby born =========================================================
-- babies: a list, one item per baby (twins are 2): sex (female or male),
-- weight_kg (may be empty). Each baby gets a file named "Baby of <mother>", in the mother's family, with her
-- phone and address, so the messages reach her. Answers the new files' ids.

create function private.record_birth(pregnancy bigint, p_born_on date, p_born_time time, babies jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  today date := private.lagos_today();
  row_now public.pregnancies;
  mum public.patients;
  baby jsonb;
  baby_sex public.patient_sex;
  weight numeric;
  new_baby bigint;
  new_birth bigint;
  made bigint[] := '{}';
begin
  select * into row_now from public.pregnancies where id = pregnancy for update;
  if row_now.id is null then
    raise exception 'No such pregnancy' using errcode = '22023';
  end if;
  perform private.check_record(row_now.mother_id);
  -- A second tap, or a birth already recorded by somebody else.
  if row_now.state <> 'expecting' then
    raise exception 'already recorded' using errcode = '23505';
  end if;
  if p_born_on is null or p_born_on > today or p_born_on < today - 90 then
    raise exception 'Pick the day the baby was born, in the last 3 months' using errcode = '22023';
  end if;
  if p_born_on = today and p_born_time is not null
     and p_born_time > (now() at time zone 'Africa/Lagos')::time + interval '5 minutes' then
    raise exception 'The time of birth is later than now' using errcode = '22023';
  end if;
  if jsonb_typeof(babies) <> 'array' or jsonb_array_length(babies) not between 1 and 4 then
    raise exception 'Add each baby, 1 to 4' using errcode = '22023';
  end if;

  select * into mum from public.patients where id = row_now.mother_id;

  for baby in select * from jsonb_array_elements(babies) loop
    if baby ->> 'sex' not in ('female', 'male') then
      raise exception 'Pick boy or girl for each baby' using errcode = '22023';
    end if;
    baby_sex := (baby ->> 'sex')::public.patient_sex;
    weight := nullif(baby ->> 'weight_kg', '')::numeric;
    insert into public.patients (
        full_name, date_of_birth, sex, category, phone, email, address, town, lga, state, country,
        next_of_kin_name, next_of_kin_relationship, next_of_kin_phone, family_id, created_by
      )
    values (
      left('Baby of ' || mum.full_name, 120), p_born_on, baby_sex, 'family', mum.phone, null,
      mum.address, mum.town, mum.lga, mum.state, mum.country,
      mum.full_name, 'Mother', mum.phone, mum.family_id, me
    )
    returning id into new_baby;
    made := made || new_baby;

    insert into public.births (pregnancy_id, mother_id, baby_id, born_on, born_time, sex, weight_kg)
    values (pregnancy, row_now.mother_id, new_baby, p_born_on, p_born_time, baby_sex, weight)
    returning id into new_birth;
    insert into public.activity_log (actor_id, action, table_name, record_id, patient_id, changed_fields)
    values (me, 'insert', 'births', new_birth::text, row_now.mother_id, array['born_on']);
  end loop;

  update public.pregnancies
  set state = 'delivered', ended_on = p_born_on, updated_by = me, updated_at = now()
  where id = pregnancy;

  return jsonb_build_object('babies', to_jsonb(made));
end;
$$;


-- ===== 9. Vaccines given ====================================================
-- The nurse ticks the vaccines of one visit from its list. A vaccine not on
-- the list is typed with Other and joins the list for everybody (CLAUDE.md
-- 7, "pick, never type"). given_on: the day given (today unless said).

create function private.record_vaccines(baby bigint, visit text, given text[], p_given_on date)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  today date := private.lagos_today();
  born date;
  allowed text[];
  clean text[];
  new_id bigint;
begin
  perform private.check_record(baby);
  select date_of_birth into born from public.patients where id = baby and voided_at is null;
  if born is null then
    raise exception 'No such baby' using errcode = '22023';
  end if;
  select vaccines into allowed from public.vaccine_visits where key = visit;
  if allowed is null then
    raise exception 'Pick the visit' using errcode = '22023';
  end if;
  select array_agg(distinct regexp_replace(trim(x), '\s+', ' ', 'g')) into clean
  from unnest(given) x where length(trim(x)) between 1 and 60;
  if clean is null or cardinality(clean) <> cardinality(given) or cardinality(clean) > 12 then
    raise exception 'Tick the vaccines given' using errcode = '22023';
  end if;
  if p_given_on is null or p_given_on > today or p_given_on < born then
    raise exception 'Pick the day the vaccines were given' using errcode = '22023';
  end if;
  begin
    insert into public.vaccinations (baby_id, visit_key, vaccines, given_on)
    values (baby, visit, clean, p_given_on)
    returning id into new_id;
  exception when unique_violation then
    raise exception 'already recorded' using errcode = '23505';
  end;
  -- A vaccine typed with Other joins this visit's list for everybody.
  -- (Only while the visit's list stays at 12 or fewer.)
  if not (clean <@ allowed) then
    update public.vaccine_visits
    set vaccines = allowed || array(select x from unnest(clean) x where not x = any(allowed))
    where key = visit
      and cardinality(allowed) + (select count(*) from unnest(clean) x where not x = any(allowed)) <= 12;
  end if;
  insert into public.activity_log (actor_id, action, table_name, record_id, patient_id, changed_fields)
  values (me, 'insert', 'vaccinations', new_id::text, baby, array['vaccines']);
  return new_id;
end;
$$;

-- A wrong entry: voided with a reason by the person who wrote it, or an admin.
create function private.void_vaccines(vaccination bigint, reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  row_now public.vaccinations;
begin
  select * into row_now from public.vaccinations where id = vaccination for update;
  if row_now.id is null or row_now.voided_at is not null then
    raise exception 'No such entry' using errcode = '22023';
  end if;
  perform private.check_record(row_now.baby_id);
  if row_now.recorded_by <> me and not private.is_admin() then
    raise exception 'Only the person who wrote it, or an admin' using errcode = '42501';
  end if;
  if coalesce(length(trim(reason)), 0) = 0 then
    raise exception 'Say why' using errcode = '22023';
  end if;
  update public.vaccinations
  set voided_at = now(), voided_by = me, void_reason = left(trim(reason), 200)
  where id = vaccination;
  insert into public.activity_log (actor_id, action, table_name, record_id, patient_id, changed_fields)
  values (me, 'update', 'vaccinations', vaccination::text, row_now.baby_id, array['voided_at']);
end;
$$;


-- ===== 10. What the screens read ============================================
-- A baby's visits: when each is due, and what was given. Reading it is
-- logged, as every medical record read.

create function private.vaccines_state(baby bigint)
returns table (visit_key text, title text, vaccines text[], due_on date,
               vaccination_id bigint, given text[], given_on date)
language plpgsql
security definer
set search_path = ''
as $$
declare
  born date;
begin
  perform private.check_record(baby);
  select date_of_birth into born from public.patients where id = baby;
  insert into public.activity_log (actor_id, action, table_name, record_id, patient_id)
  values ((select auth.uid()), 'read', 'vaccinations', baby::text, baby);
  return query
    select v.key, v.title, v.vaccines, born + v.age_days, g.id, g.vaccines, g.given_on
    from public.vaccine_visits v
    left join public.vaccinations g
      on g.baby_id = baby and g.visit_key = v.key and g.voided_at is null
    order by v.sort;
end;
$$;

-- A mother's pregnancy now (or the last one), and its babies, for the top of
-- her file: the countdown and the Baby born button.
create function private.pregnancy_state(mother bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  answer jsonb;
begin
  perform private.check_record(mother);
  select jsonb_build_object(
           'id', p.id, 'state', p.state, 'due_on', p.due_on,
           'gone_months', p.gone_months, 'gone_weeks', p.gone_weeks, 'gone_days', p.gone_days,
           'ended_on', p.ended_on,
           'babies', coalesce((
             select jsonb_agg(jsonb_build_object(
                      'baby_id', b.baby_id, 'sex', b.sex, 'born_on', b.born_on,
                      'born_time', b.born_time, 'weight_kg', b.weight_kg) order by b.id)
             from public.births b where b.pregnancy_id = p.id), '[]'::jsonb))
  into answer
  from public.pregnancies p
  where p.mother_id = mother
  order by (p.state = 'expecting') desc, p.created_at desc
  limit 1;
  insert into public.activity_log (actor_id, action, table_name, record_id, patient_id)
  values ((select auth.uid()), 'read', 'pregnancies', mother::text, mother);
  return answer;
end;
$$;

-- Due for birth: every pregnancy due in the next 30 days or overdue, with the
-- midwife who last saw the mother at antenatal. For the nurses (the
-- midwives, any of whom may deliver the baby) and the admin (Anthony,
-- 2026-12-15, request 324); names and numbers only, no notes.
create function private.births_due()
returns table (pregnancy_id bigint, mother_id bigint, full_name text, patient_number text,
               due_on date, days_left integer, midwife_id uuid, midwife_name text)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not exists (select 1 from public.staff
                 where id = (select auth.uid()) and is_active and role in ('nurse', 'admin')) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  return query
    select p.id, m.id, m.full_name, m.patient_number, p.due_on,
           (p.due_on - private.lagos_today())::integer,
           last_visit.recorded_by, s.full_name
    from public.pregnancies p
    join public.patients m on m.id = p.mother_id and m.voided_at is null
    left join lateral (
      select v.recorded_by from public.antenatal_visits v
      where v.patient_id = p.mother_id and v.voided_at is null
      order by v.visit_on desc, v.id desc limit 1
    ) last_visit on true
    left join public.staff s on s.id = last_visit.recorded_by
    where p.state = 'expecting'
      and p.due_on <= private.lagos_today() + 30
    order by p.due_on;
end;
$$;


-- ===== 11. The admin changes a visit's vaccines =============================

create function private.set_vaccine_visit(visit text, given_list text[])
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  clean text[];
begin
  if not private.is_admin() then
    raise exception 'Only the admin changes the vaccine list' using errcode = '42501';
  end if;
  select array_agg(distinct trim(x)) into clean from unnest(given_list) x where length(trim(x)) between 1 and 60;
  if clean is null or cardinality(clean) not between 1 and 12 then
    raise exception 'List 1 to 12 vaccines' using errcode = '22023';
  end if;
  update public.vaccine_visits
  set vaccines = clean, changed_by = (select auth.uid()), changed_at = now()
  where key = visit;
  if not found then
    raise exception 'Pick the visit' using errcode = '22023';
  end if;
  insert into public.activity_log (actor_id, action, table_name, record_id, changed_fields)
  values ((select auth.uid()), 'update', 'vaccine_visits', visit, array['vaccines']);
end;
$$;


-- ===== 12. The 3 new messages, switched off =================================

insert into public.message_kinds (key, title, sort, channel, wa_template, wa_template_first, sms_text) values
  ('vaccine_tomorrow', 'Baby''s vaccines, the day before', 7, 'whatsapp',
   'rhema_vaccine_tomorrow', 'rhema_vaccine_tomorrow_first',
   'RHEMA Medical Center: {name} is due for vaccines tomorrow, {date}. Please bring the baby and the vaccine card.'),
  ('vaccine_missed', 'Baby''s vaccines, missed', 8, 'whatsapp',
   'rhema_vaccine_missed', 'rhema_vaccine_missed_first',
   'RHEMA Medical Center: {name} has vaccines that were due on {date}. Please bring the baby and the vaccine card soon.'),
  ('lab_ready', 'Lab results ready', 9, 'whatsapp',
   'rhema_lab_ready', 'rhema_lab_ready_first',
   'RHEMA Medical Center: Dear {name}, your test results are ready. Please come and see the doctor.');


-- ===== 13. Who is due today, with the new messages ==========================
-- The same as 20261214062417, plus:
--   - vaccine_tomorrow: the day before a visit not given yet, for a baby who
--     has had at least one vaccine recorded here, from the 6 week visit on;
--   - vaccine_missed: 7 days after a visit that is still not given;
--   - lab_ready: a request completed today that was made on an earlier day,
--     for a patient who is not admitted. A same day result is the lab
--     scientist's button (section 14).

create or replace function private.messages_due(day date)
returns table (patient_id bigint, kind text, about_on date)
language sql
stable
security definer
set search_path = ''
as $$
  with antenatal as (
    select distinct on (v.patient_id) v.patient_id, v.return_on, v.visit_on as set_on
    from public.antenatal_visits v
    where v.voided_at is null and v.return_on is not null
    order by v.patient_id, v.visit_on desc, v.id desc
  ),
  appointment as (
    select distinct on (n.patient_id) n.patient_id, n.come_back_on as return_on,
           (n.created_at at time zone 'Africa/Lagos')::date as set_on
    from public.consultation_notes n
    where n.voided_at is null and n.come_back_on is not null
    order by n.patient_id, n.created_at desc, n.id desc
  ),
  -- Each visit not given yet, for babies whose vaccines have started here.
  vaccine_due as (
    select b.id as patient_id, b.date_of_birth + v.age_days as due_on
    from public.patients b
    cross join public.vaccine_visits v
    where v.age_days > 0
      and exists (select 1 from public.vaccinations g where g.baby_id = b.id and g.voided_at is null)
      and not exists (select 1 from public.vaccinations g
                      where g.baby_id = b.id and g.visit_key = v.key and g.voided_at is null)
  ),
  due as (
    select a.patient_id, 'antenatal_tomorrow' as kind, a.return_on as about_on from antenatal a
      where a.return_on - a.set_on >= 7 and a.return_on - 1 = day
    union all
    select a.patient_id, 'antenatal_today', a.return_on from antenatal a
      where a.return_on - a.set_on < 7 and a.return_on = day
    union all
    select p.patient_id, 'appointment_tomorrow', p.return_on from appointment p
      where p.return_on - p.set_on >= 7 and p.return_on - 1 = day
    union all
    select p.patient_id, 'appointment_today', p.return_on from appointment p
      where p.return_on - p.set_on < 7 and p.return_on = day
    union all
    -- A 29 February birthday is wished on 28 February in other years.
    select pt.id, 'birthday', day from public.patients pt
      where (extract(month from pt.date_of_birth), extract(day from pt.date_of_birth))
            = (extract(month from day), extract(day from day))
         or (extract(month from pt.date_of_birth) = 2 and extract(day from pt.date_of_birth) = 29
             and extract(month from day) = 2 and extract(day from day) = 28
             and extract(day from (make_date(extract(year from day)::int, 3, 1) - 1)) = 28)
    union all
    select s.patient_id, 'check_in', (s.discharged_at at time zone 'Africa/Lagos')::date
      from public.admissions s
      where s.discharged_at is not null
        and (s.discharged_at at time zone 'Africa/Lagos')::date = day - 3
    union all
    select d.patient_id, 'vaccine_tomorrow', d.due_on from vaccine_due d
      where d.due_on - 1 = day
    union all
    select d.patient_id, 'vaccine_missed', d.due_on from vaccine_due d
      where d.due_on + 7 = day
    union all
    select r.patient_id, 'lab_ready', day from public.lab_requests r
      where r.status = 'completed'
        and (r.completed_at at time zone 'Africa/Lagos')::date = day
        and (r.requested_at at time zone 'Africa/Lagos')::date < day
        and not exists (select 1 from public.admissions s
                        where s.patient_id = r.patient_id and s.discharged_at is null)
  )
  select distinct d.patient_id, d.kind, d.about_on
  from due d
  join public.patients pt on pt.id = d.patient_id
  join public.message_kinds k on k.key = d.kind
  where pt.voided_at is null
    and pt.phone is not null
    and k.switched_on
    and not private.phone_stopped(pt.phone);
$$;

revoke execute on function private.messages_due(date) from public, anon, authenticated;


-- ===== 14. "Tell the patient": a result ready the same day ==================
-- The lab scientist presses it when the patient has already left. It queues
-- one "results ready" message for today; the Worker sends it within 2 hours
-- (between 8 am and 7 pm). Answers: queued, already, switched_off, no_phone,
-- stopped, in_hospital or not_complete.

create function private.tell_result_ready(request bigint)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  today date := private.lagos_today();
  req public.lab_requests;
  pt public.patients;
  added integer;
begin
  if not private.has_permission('lab') then
    raise exception 'Only the Lab tells a patient' using errcode = '42501';
  end if;
  select * into req from public.lab_requests where id = request;
  if req.id is null or req.status <> 'completed' then
    return 'not_complete';
  end if;
  if exists (select 1 from public.admissions s
             where s.patient_id = req.patient_id and s.discharged_at is null) then
    return 'in_hospital';
  end if;
  if not (select switched_on from public.message_kinds where key = 'lab_ready') then
    return 'switched_off';
  end if;
  select * into pt from public.patients where id = req.patient_id;
  if pt.phone is null or pt.voided_at is not null then
    return 'no_phone';
  end if;
  if private.phone_stopped(pt.phone) then
    return 'stopped';
  end if;

  insert into public.message_queue (patient_id, kind, about_on, send_on, first_message)
  values (pt.id, 'lab_ready', today, today,
          not exists (
            select 1 from public.message_queue q
            join public.patients other on other.id = q.patient_id
            where other.phone = pt.phone
              and q.status in ('sent', 'delivered', 'read', 'sms_sent', 'sms_delivered')))
  on conflict do nothing;
  get diagnostics added = row_count;
  if added = 0 then
    return 'already';
  end if;
  insert into public.activity_log (actor_id, action, table_name, record_id, patient_id, changed_fields)
  values (me, 'insert', 'message_queue', request::text, pt.id, array['lab_ready']);
  return 'queued';
end;
$$;


-- ===== 15. Grants, and the public doors the screens call ====================

revoke execute on function private.set_due_date(bigint, smallint, smallint, smallint)                from public, anon;
revoke execute on function private.end_pregnancy(bigint)                    from public, anon;
revoke execute on function private.record_birth(bigint, date, time, jsonb)        from public, anon;
revoke execute on function private.record_vaccines(bigint, text, text[], date)    from public, anon;
revoke execute on function private.void_vaccines(bigint, text)                    from public, anon;
revoke execute on function private.vaccines_state(bigint)                         from public, anon;
revoke execute on function private.pregnancy_state(bigint)                        from public, anon;
revoke execute on function private.births_due()                                   from public, anon;
revoke execute on function private.set_vaccine_visit(text, text[])                from public, anon;
revoke execute on function private.tell_result_ready(bigint)                      from public, anon;
grant  execute on function private.set_due_date(bigint, smallint, smallint, smallint)                to authenticated;
grant  execute on function private.end_pregnancy(bigint)                    to authenticated;
grant  execute on function private.record_birth(bigint, date, time, jsonb)        to authenticated;
grant  execute on function private.record_vaccines(bigint, text, text[], date)    to authenticated;
grant  execute on function private.void_vaccines(bigint, text)                    to authenticated;
grant  execute on function private.vaccines_state(bigint)                         to authenticated;
grant  execute on function private.pregnancy_state(bigint)                        to authenticated;
grant  execute on function private.births_due()                                   to authenticated;
grant  execute on function private.set_vaccine_visit(text, text[])                to authenticated;
grant  execute on function private.tell_result_ready(bigint)                      to authenticated;

create function public.set_due_date(mother bigint, months_gone smallint,
                                    weeks_gone smallint default 0, days_gone smallint default 0)
returns bigint language sql set search_path = ''
as $$ select private.set_due_date(mother, months_gone, weeks_gone, days_gone); $$;

create function public.end_pregnancy(pregnancy bigint)
returns text language sql set search_path = ''
as $$ select private.end_pregnancy(pregnancy); $$;

create function public.record_birth(pregnancy bigint, born_on date, born_time time, babies jsonb)
returns jsonb language sql set search_path = ''
as $$ select private.record_birth(pregnancy, born_on, born_time, babies); $$;

create function public.record_vaccines(baby bigint, visit text, given text[], given_on date)
returns bigint language sql set search_path = ''
as $$ select private.record_vaccines(baby, visit, given, given_on); $$;

create function public.void_vaccines(vaccination bigint, reason text)
returns void language sql set search_path = ''
as $$ select private.void_vaccines(vaccination, reason); $$;

create function public.vaccines_state(baby bigint)
returns table (visit_key text, title text, vaccines text[], due_on date,
               vaccination_id bigint, given text[], given_on date)
language sql set search_path = ''
as $$ select * from private.vaccines_state(baby); $$;

create function public.pregnancy_state(mother bigint)
returns jsonb language sql set search_path = ''
as $$ select private.pregnancy_state(mother); $$;

create function public.births_due()
returns table (pregnancy_id bigint, mother_id bigint, full_name text, patient_number text,
               due_on date, days_left integer, midwife_id uuid, midwife_name text)
language sql set search_path = ''
as $$ select * from private.births_due(); $$;

create function public.set_vaccine_visit(visit text, given_list text[])
returns void language sql set search_path = ''
as $$ select private.set_vaccine_visit(visit, given_list); $$;

create function public.tell_result_ready(request bigint)
returns text language sql set search_path = ''
as $$ select private.tell_result_ready(request); $$;

revoke execute on function public.set_due_date(bigint, smallint, smallint, smallint)                from public, anon;
revoke execute on function public.end_pregnancy(bigint)                    from public, anon;
revoke execute on function public.record_birth(bigint, date, time, jsonb)        from public, anon;
revoke execute on function public.record_vaccines(bigint, text, text[], date)    from public, anon;
revoke execute on function public.void_vaccines(bigint, text)                    from public, anon;
revoke execute on function public.vaccines_state(bigint)                         from public, anon;
revoke execute on function public.pregnancy_state(bigint)                        from public, anon;
revoke execute on function public.births_due()                                   from public, anon;
revoke execute on function public.set_vaccine_visit(text, text[])                from public, anon;
revoke execute on function public.tell_result_ready(bigint)                      from public, anon;
grant  execute on function public.set_due_date(bigint, smallint, smallint, smallint)                to authenticated;
grant  execute on function public.end_pregnancy(bigint)                    to authenticated;
grant  execute on function public.record_birth(bigint, date, time, jsonb)        to authenticated;
grant  execute on function public.record_vaccines(bigint, text, text[], date)    to authenticated;
grant  execute on function public.void_vaccines(bigint, text)                    to authenticated;
grant  execute on function public.vaccines_state(bigint)                         to authenticated;
grant  execute on function public.pregnancy_state(bigint)                        to authenticated;
grant  execute on function public.births_due()                                   to authenticated;
grant  execute on function public.set_vaccine_visit(text, text[])                to authenticated;
grant  execute on function public.tell_result_ready(bigint)                      to authenticated;
