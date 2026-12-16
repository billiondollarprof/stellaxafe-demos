-- =============================================================================
-- 20261215045139_void_and_time_guard.sql
--
-- What this is: two guards found by the attack test on a throwaway copy
-- (request 327c, 2026-12-15).
--   1. A void cannot be taken back, and nobody voids in another person's
--      name. Today a clinician who can open a record could clear someone
--      else's void (bring a struck out entry back), or void with no name.
--   2. A new entry cannot be dated in the past, or arrive already voided.
--      Today the app's own insert could carry its own created_at and void
--      columns, so an entry could be backdated by hand.
--   3. A device for alerts must be a real push service. Today any https
--      address was accepted.
--
-- Why: Anthony, 2026-12-15: "And then the agent attack with the throwaway
-- copy as well. Whatever fix you find... you should plan a fix for them
-- and run the fix."
--
-- Rules:
--   - The guards act only on writes made straight through the app's door
--     (the authenticated role). The hospital's own functions (security
--     definer, running as the owner) are left exactly as they are.
--   - The app keeps working as today: it never sends created_at, never
--     un-voids, and always voids in the signed in person's own name.
--   - A void is made only in the signed in person's own name, and is
--     stamped with the database clock.
--
-- Never: let a struck out medical entry come back, or carry another
-- person's name, or a date the database did not give it.
-- =============================================================================


-- ===== 1. The guard for voids and dates =====
-- One function serves every table below. The tables do not all have the
-- same columns (two have no created_at), so the new values are written
-- with jsonb_populate_record (fill a row from a list of name and value
-- pairs), which simply skips a name the table does not have.

create function private.guard_void_and_time()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  -- Only a write made straight through the app's door is guarded. The
  -- hospital's own functions run as their owner and are trusted.
  if current_user <> 'authenticated' then
    return new;
  end if;

  -- A new entry: the database gives the time, and it starts not voided.
  if tg_op = 'INSERT' then
    new := jsonb_populate_record(new, jsonb_build_object(
      'created_at', now(),
      'voided_at', null,
      'voided_by', null,
      'void_reason', null));
    return new;
  end if;

  -- An entry already voided: its void can never be changed or cleared.
  if old.voided_at is not null then
    if new.voided_at is distinct from old.voided_at
       or new.voided_by is distinct from old.voided_by
       or new.void_reason is distinct from old.void_reason then
      raise exception 'A void cannot be changed or taken back' using errcode = '42501';
    end if;
    return new;
  end if;

  -- Being voided now: only in the signed in person's own name (a missing
  -- name is refused too), and at the database clock's time.
  if new.voided_at is not null then
    if new.voided_by is distinct from (select auth.uid()) then
      raise exception 'A void is made in your own name only' using errcode = '42501';
    end if;
    new := jsonb_populate_record(new, jsonb_build_object('voided_at', now()));
    return new;
  end if;

  -- Not voided: no name or reason can be left on it.
  new := jsonb_populate_record(new, jsonb_build_object(
    'voided_by', null,
    'void_reason', null));
  return new;
end;
$$;

revoke all on function private.guard_void_and_time() from public, anon, authenticated;


-- ===== 2. The guard on every table the app can void =====
-- These are the 13 tables where the app's door may write the void columns
-- (checked on the throwaway copy, 2026-12-15).

create trigger allergies_guard_void before insert or update on public.allergies
  for each row execute function private.guard_void_and_time();
create trigger antenatal_tests_guard_void before insert or update on public.antenatal_tests
  for each row execute function private.guard_void_and_time();
create trigger antenatal_visits_guard_void before insert or update on public.antenatal_visits
  for each row execute function private.guard_void_and_time();
create trigger conditions_guard_void before insert or update on public.conditions
  for each row execute function private.guard_void_and_time();
create trigger consultation_notes_guard_void before insert or update on public.consultation_notes
  for each row execute function private.guard_void_and_time();
create trigger medications_given_guard_void before insert or update on public.medications_given
  for each row execute function private.guard_void_and_time();
create trigger nursing_notes_guard_void before insert or update on public.nursing_notes
  for each row execute function private.guard_void_and_time();
create trigger operation_consents_guard_void before insert or update on public.operation_consents
  for each row execute function private.guard_void_and_time();
create trigger patient_medications_guard_void before insert or update on public.patient_medications
  for each row execute function private.guard_void_and_time();
create trigger patients_guard_void before insert or update on public.patients
  for each row execute function private.guard_void_and_time();
create trigger previous_pregnancies_guard_void before insert or update on public.previous_pregnancies
  for each row execute function private.guard_void_and_time();
create trigger vital_extras_guard_void before insert or update on public.vital_extras
  for each row execute function private.guard_void_and_time();
create trigger vital_signs_guard_void before insert or update on public.vital_signs
  for each row execute function private.guard_void_and_time();


-- ===== 3. Alerts go only to real push services =====
-- The same list the Worker keeps (worker/src/push.ts, PUSH_HOSTS): Google,
-- Mozilla, Apple and Microsoft. "not valid" means rows already there are
-- not checked, so this cannot fail on a device saved before today; every
-- new or changed row is checked.

alter table public.push_devices
  add constraint push_devices_real_push_service check (
    endpoint ~ '^https://(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|([a-z0-9-]+\.)*push\.apple\.com|([a-z0-9-]+\.)*notify\.windows\.com)/'
  ) not valid;
