-- =============================================================================
-- 20261202065807_discharge_with_pin.sql
--
-- What this is: discharging a patient now needs the person's own PIN as the
-- last step, and follows the money rules below. Only a function changes, no
-- table.
--
-- Why: Anthony, 2026-11-27 (request 260) and 2026-12-02 (request 273): "Anytime
-- a patient is being discharged, the last part should request for PIN."
-- "The front desk can discharge a patient, the doctor can discharge a patient,
-- the admin can discharge a patient, anybody with consultant room... no one
-- else." "If the bills are not yet prepared, the system should refuse the front
-- desk... if the bills are prepared and the person has paid their money, then
-- allow the front desk." "Until the person's money balance is 0, the doctor
-- cannot discharge a patient, except they are discharging the patient on
-- credit." "Front desk can only discharge someone who has finished paying."
--
-- Rules:
--   - Who may discharge: the Front Desk, a doctor, the matron, the admin.
--   - The Front Desk only when a bill is prepared for the stay and nothing is
--     owed. They never discharge on credit.
--   - A doctor, the matron or the admin when nothing is owed, or on credit
--     (asked for on purpose, and the stay's balance stays owing).
--   - The last step is the person's OWN PIN, checked here with the same lock
--     as the lock screen (5 wrong tries). The answer says what happened.
--   - The old one-argument door only answers "pin_needed", so nobody can skip
--     the PIN.
--
-- Never: discharge without the signed in person's own correct PIN.
-- =============================================================================


-- ===== 1. Who may discharge =====
create or replace function private.can_discharge()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select (select private.is_doctor())
      or (select private.is_front_desk())
      or (select private.is_admin())
      or exists (select 1 from public.staff
                 where id = (select auth.uid()) and is_active and role = 'matron');
$$;

-- Discharge on credit: not the Front Desk.
create function private.can_discharge_on_credit()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select (select private.is_doctor())
      or (select private.is_admin())
      or exists (select 1 from public.staff
                 where id = (select auth.uid()) and is_active and role = 'matron');
$$;

revoke execute on function private.can_discharge_on_credit() from public, anon;
grant  execute on function private.can_discharge_on_credit() to authenticated;


-- ===== 2. The old one-argument door only says a PIN is needed =====
create or replace function private.discharge_patient(patient bigint)
returns text
language sql
stable
set search_path = ''
as $$
  select 'pin_needed'::text;
$$;


-- ===== 3. Discharge with the PIN =====
-- Answers: discharged, not_admitted, owes, no_bill, no_pin, locked, wrong_pin.
create function private.discharge_patient(patient bigint, pin text, on_credit boolean)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  stay public.admissions;
  owed numeric(12, 2);
  deposit bigint;
  checked text;
begin
  if not (select private.can_discharge()) then
    raise exception 'Only the Front Desk, a doctor, the matron or the admin discharges a patient' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtext('admit:' || patient::text));
  select * into stay from public.admissions where patient_id = patient and discharged_at is null;
  if not found then
    return 'not_admitted';
  end if;

  -- What the stay still owes, worked out as the bill statement does.
  owed := (private.bill_statement(patient) ->> 'balance')::numeric;

  -- Money first: owing needs a credit discharge by someone allowed to.
  if owed > 0 and not (coalesce(on_credit, false) and (select private.can_discharge_on_credit())) then
    return 'owes';
  end if;
  -- The Front Desk alone: a bill must have been prepared for this stay.
  if not (select private.can_discharge_on_credit())
     and not exists (select 1 from public.bills where admission_id = stay.id and status <> 'voided') then
    return 'no_bill';
  end if;

  -- The last step: this person's own PIN.
  checked := private.check_my_pin(pin);
  if checked = 'no_pin' then return 'no_pin'; end if;
  if checked = 'locked' then return 'locked'; end if;
  if checked <> 'ok' then return 'wrong_pin'; end if;

  if owed <= 0 then
    -- The stay's latest deposit stands as the payment of what it covered.
    select id into deposit from public.payments
    where patient_id = patient and purpose = 'deposit' and voided_at is null
      and received_at >= stay.admitted_at
    order by received_at desc limit 1;
    if deposit is not null then
      update public.prescriptions
         set payment_id = deposit,
             status = case when status = 'awaiting_payment' then 'awaiting_dispense'::public.prescription_status else status end
       where payment_id is null and status <> 'voided'
         and id in (select unnest(b.covers_prescriptions) from public.bills b
                    where b.admission_id = stay.id and b.status = 'awaiting_payment');
      update public.lab_requests
         set payment_id = deposit,
             status = case when status = 'awaiting_payment' then 'awaiting_test'::public.lab_status else status end
       where payment_id is null and status <> 'voided'
         and id in (select unnest(b.covers_labs) from public.bills b
                    where b.admission_id = stay.id and b.status = 'awaiting_payment');
    end if;
    update public.bills set status = 'paid'
     where admission_id = stay.id and status = 'awaiting_payment';
  end if;


  update public.admissions
     set discharged_at = now(), discharged_by = (select auth.uid())
   where id = stay.id;
  return 'discharged';
end;
$$;

revoke execute on function private.discharge_patient(bigint, text, boolean) from public, anon;
grant  execute on function private.discharge_patient(bigint, text, boolean) to authenticated;

create function public.discharge_patient(patient bigint, pin text, on_credit boolean default false)
returns text
language sql
security invoker
set search_path = ''
as $$
  select private.discharge_patient(patient, pin, on_credit);
$$;

revoke execute on function public.discharge_patient(bigint, text, boolean) from public, anon;
grant  execute on function public.discharge_patient(bigint, text, boolean) to authenticated;
