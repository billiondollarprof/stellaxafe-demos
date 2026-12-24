-- =============================================================================
-- 20261224160000_the_hospitals_own_date.sql
--
-- What this is: "today" in the database is the day in Nigeria (request 366).
--
-- Why: the database's own date is 1 hour behind Nigeria. From 00:00 to 01:00
-- it still said yesterday, so a baby born at 00:20 was refused as born in the
-- future. Anthony, 2026-12-24: "you make the date fix".
--
-- Each rule is dropped and put back in one statement, the same but for the
-- date. No record is changed: Nigeria's date is never behind the old one, so
-- every date already saved still passes.
--
-- Never: use the database's own date here again. Test 106 looks for it.
-- =============================================================================


-- ===== 1. A date that cannot be in the future =====
alter table public.patients
  drop constraint patients_date_of_birth_check,
  add constraint patients_date_of_birth_check
  check (date_of_birth <= (now() at time zone 'Africa/Lagos')::date);
alter table public.patients
  drop constraint patients_first_registered_on_check,
  add constraint patients_first_registered_on_check
  check (first_registered_on is null
         or (first_registered_on >= date '1950-01-01' and first_registered_on <= (now() at time zone 'Africa/Lagos')::date));
alter table public.medical_profiles
  drop constraint medical_profiles_last_menstrual_period_check,
  add constraint medical_profiles_last_menstrual_period_check
  check (last_menstrual_period <= (now() at time zone 'Africa/Lagos')::date);
alter table public.antenatal_visits
  drop constraint antenatal_visits_visit_on_check,
  add constraint antenatal_visits_visit_on_check
  check (visit_on <= (now() at time zone 'Africa/Lagos')::date);
alter table public.antenatal_tests
  drop constraint antenatal_tests_tested_on_check,
  add constraint antenatal_tests_tested_on_check
  check (tested_on <= (now() at time zone 'Africa/Lagos')::date);
alter table public.previous_pregnancies
  drop constraint previous_pregnancies_born_on_check,
  add constraint previous_pregnancies_born_on_check
  check (born_on <= (now() at time zone 'Africa/Lagos')::date);
alter table public.operation_consents
  drop constraint operation_consents_consented_on_check,
  add constraint operation_consents_consented_on_check
  check (consented_on <= (now() at time zone 'Africa/Lagos')::date);
alter table public.operation_consents
  drop constraint operation_consents_witnessed_on_check,
  add constraint operation_consents_witnessed_on_check
  check (witnessed_on <= (now() at time zone 'Africa/Lagos')::date);
alter table public.media_consents
  drop constraint media_consents_consented_on_check,
  add constraint media_consents_consented_on_check
  check (consented_on <= (now() at time zone 'Africa/Lagos')::date);


-- ===== 2. The date a line gets when none is given =====
alter table public.antenatal_visits alter column visit_on set default (now() at time zone 'Africa/Lagos')::date;
alter table public.announcements alter column show_until set default ((now() at time zone 'Africa/Lagos')::date + 7);


-- ===== 3. Announcements: the days they may show =====
CREATE OR REPLACE FUNCTION private.send_announcement(body text, show_until date, client_key uuid)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  earlier bigint;
  new_one bigint;
  -- Today in Nigeria (request 366).
  today constant date := (now() at time zone 'Africa/Lagos')::date;
begin
  if not private.has_permission('announce') then
    raise exception 'Only staff with the Announce permission can announce' using errcode = '42501';
  end if;
  if show_until is not null and (show_until < today or show_until > today + 90) then
    raise exception 'Choose a date within the next 90 days' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtext('announcement:' || client_key::text));
  select id into earlier from public.announcements a where a.client_key = send_announcement.client_key;
  if earlier is not null then
    return earlier;
  end if;
  insert into public.announcements (body, show_until, client_key)
  values (trim(body), coalesce(show_until, today + 7), client_key)
  returning id into new_one;
  return new_one;
end;
$$;
