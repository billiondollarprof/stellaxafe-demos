-- =============================================================================
-- 20261221141816_immunisation_switch.sql: Immunisation becomes one switch
-- (request 354).
--
-- What this is: a small table of hospital switches, with the first one,
-- "immunisation", OFF. While it is off, the baby's vaccines cannot be
-- recorded, removed, listed or changed, and no vaccine reminder is worked out.
-- Pregnancy tracking, births, the baby's own file and every other message
-- are not touched.
--
-- Why: Anthony, 2026-12-21: "if the immunization reminder is turned on, then
-- the parts where it is required... turns on. If it's switched off, it stays
-- off... this is not just for Rhema, we are still reusing it, so the hospital
-- that needs it will have it switched on." Rhema starts with it off. His yes
-- to the SQL batch: 2026-12-21.
--
-- Rules:
--   - Every signed in staff member can read the switches (the screens hide
--     the vaccine parts while it is off). Nobody writes the table directly.
--   - Only an admin changes a switch, through set_feature, and it is logged.
--   - Switching Immunisation on does not switch the two vaccine messages on:
--     they keep their own On/Off in Automations.
--
-- Never: let a vaccine be recorded, or a vaccine reminder queued, while the
-- switch is off.
-- =============================================================================


-- ===== 1. The switches =====
create table public.feature_switches (
  key         text primary key check (key ~ '^[a-z_]{1,40}$'),
  title       text not null,
  switched_on boolean not null default false,
  changed_by  uuid references public.staff (id),
  changed_at  timestamptz not null default now()
);
revoke all on public.feature_switches from anon, authenticated;
alter table public.feature_switches enable row level security;
grant select on public.feature_switches to authenticated;
create policy feature_switches_read on public.feature_switches
  for select to authenticated using ((select private.is_active_staff()));

insert into public.feature_switches (key, title) values
  ('immunisation', 'Immunisation (baby vaccines and their reminders)');


-- ===== 2. Is a switch on =====
create function private.feature_on(switch_key text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select switched_on from public.feature_switches where key = switch_key), false);
$$;
revoke execute on function private.feature_on(text) from public, anon, authenticated;


-- ===== 3. The admin's door =====
create function private.set_feature(switch_key text, turn_on boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not private.is_admin() then
    raise exception 'Only an admin changes a switch' using errcode = '42501';
  end if;
  if turn_on is null then
    raise exception 'Say on or off' using errcode = '22023';
  end if;
  update public.feature_switches
  set switched_on = turn_on, changed_by = (select auth.uid()), changed_at = now()
  where key = switch_key;
  if not found then
    raise exception 'No such switch' using errcode = '22023';
  end if;
  insert into public.activity_log (actor_id, action, table_name, record_id, changed_fields)
  values ((select auth.uid()), 'update', 'feature_switches', switch_key, array['switched_on']);
end;
$$;
revoke execute on function private.set_feature(text, boolean) from public, anon;
grant  execute on function private.set_feature(text, boolean) to authenticated;

create function public.set_feature(switch_key text, turn_on boolean)
returns void language sql set search_path = ''
as $$ select private.set_feature(switch_key, turn_on); $$;


-- ===== 4. The vaccine doors refuse while it is off =====
-- Each function below is the same as in 20261215013615_births_and_vaccines.sql,
-- with one added check at the top.

create or replace function private.record_vaccines(baby bigint, visit text, given text[], p_given_on date)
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
  if not private.feature_on('immunisation') then
    raise exception 'Immunisation is switched off' using errcode = '22023';
  end if;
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

create or replace function private.void_vaccines(vaccination bigint, reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  row_now public.vaccinations;
begin
  if not private.feature_on('immunisation') then
    raise exception 'Immunisation is switched off' using errcode = '22023';
  end if;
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

create or replace function private.set_vaccine_visit(visit text, given_list text[])
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  clean text[];
begin
  if not private.feature_on('immunisation') then
    raise exception 'Immunisation is switched off' using errcode = '22023';
  end if;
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

create or replace function private.vaccines_state(baby bigint)
returns table (visit_key text, title text, vaccines text[], due_on date,
               vaccination_id bigint, given text[], given_on date)
language plpgsql
security definer
set search_path = ''
as $$
declare
  born date;
begin
  -- Switched off: the baby has no vaccine visits to show.
  if not private.feature_on('immunisation') then
    return;
  end if;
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

-- ===== 5. Who is due today: vaccine reminders only while it is on =====
-- The same function as in 20261218170520_birthday_email.sql, with one added
-- condition on the two vaccine messages.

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
    -- Never on the day of birth itself (Anthony, 2026-12-18).
    select pt.id, 'birthday', day from public.patients pt
      where pt.date_of_birth < day
        and ((extract(month from pt.date_of_birth), extract(day from pt.date_of_birth))
               = (extract(month from day), extract(day from day))
             or (extract(month from pt.date_of_birth) = 2 and extract(day from pt.date_of_birth) = 29
                 and extract(month from day) = 2 and extract(day from day) = 28
                 and extract(day from (make_date(extract(year from day)::int, 3, 1) - 1)) = 28))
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
    -- The two vaccine messages are worked out only while Immunisation is on.
    and (k.key not in ('vaccine_tomorrow', 'vaccine_missed') or private.feature_on('immunisation'))
    and not private.phone_stopped(pt.phone);
$$;
