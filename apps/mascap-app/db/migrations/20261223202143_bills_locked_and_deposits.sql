-- =============================================================================
-- 20261223202143_bills_locked_and_deposits.sql
--
-- What this is: the money rules of request 365.
--   1. A bill's amounts are its maker's. The Front Desk takes exactly what is
--      left to pay. Only an admin, or the person who made a bill, changes it,
--      and only before it is paid. What it said before is kept.
--   2. Whoever prepares a bill can give a discount on it, while preparing it or
--      after, and an admin on any bill.
--   3. Part of a bill is a deposit: it is taken off what is left to pay.
--   4. Only an admin makes or changes a standard price. A lab price the
--      Laboratory proposes waits for the admin, however long.
--   5. A price the doctor set, or a standard price, is taken as it is at the
--      Front Desk, for lab tests, drugs, cards and consultations. With neither,
--      the Front Desk types it.
--
-- Why: Anthony, 2026-12-23: "Front desk can edit the doctor's bill. It
-- shouldn't be. Only an admin or who prepared it should." "Only an admin can
-- make a price standard and only an admin can change the standard price."
-- "Any money paid that is not paid to clear their bill is called deposit."
-- "Anyone who can prepare bill today... can give discount." This replaces
-- request 239 (a set price is only a suggestion), and the 72 hours of 208.
--
-- Rules:
--   - Taking money stays with the Front Desk and Admin roles (353).
--   - Everybody at work reads bills, and so what a bill said before.
--   - A paid or cancelled bill never changes.
--
-- Never: let the Front Desk decide an amount somebody else set.
-- =============================================================================


-- ===== 1. What a bill said before each change =====
create table public.bill_edits (
  id              bigint generated always as identity primary key,
  bill_id         bigint not null references public.bills (id),
  edited_by       uuid not null default auth.uid() references public.staff (id),
  edited_at       timestamptz not null default now(),
  lines_before    jsonb not null,
  note_before     text,
  discount_before numeric(12, 2) not null
);
create index bill_edits_bill_idx on public.bill_edits (bill_id, edited_at desc);
create index bill_edits_edited_by_idx on public.bill_edits (edited_by);

revoke all on table public.bill_edits from public, anon, authenticated;
alter table public.bill_edits enable row level security;
grant select on table public.bill_edits to authenticated;
create policy bill_edits_read on public.bill_edits for select to authenticated
  using ((select private.is_active_staff()));
create trigger bill_edits_activity after insert or update on public.bill_edits
  for each row execute function private.write_activity();


-- ===== 2. Deposits on a bill =====
-- A deposit while the patient is in the hospital belongs to the stay, as
-- before. Any other deposit names its bill.
alter table public.payments add column for_bill bigint references public.bills (id);
create index payments_for_bill_idx on public.payments (for_bill) where for_bill is not null;
-- The deposits on this bill so far, so staff who may not read payments still
-- see what is left.
alter table public.bills add column deposited numeric(12, 2) not null default 0 check (deposited >= 0);


-- ===== 3. Small helpers =====
-- Who may change a bill: an admin, or its maker while they still prepare bills.
create function private.may_change_bill(made_by uuid)
returns boolean language sql stable security definer set search_path = ''
as $$
  select (select private.is_admin())
      or (made_by = (select auth.uid()) and (select private.sets_prices()));
$$;
revoke execute on function private.may_change_bill(uuid) from public, anon, authenticated;

-- The admin's standard price of one thing, or nothing.
create function private.standard_price(p_kind text, p_item text)
returns numeric language sql stable security definer set search_path = ''
as $$
  select amount from public.price_list
  where kind = p_kind and lower(trim(item)) = lower(trim(p_item));
$$;
revoke execute on function private.standard_price(text, text) from public, anon, authenticated;

-- The card fee for this patient's kind of card, as the app fills it in
-- (cardPriceFor in web/lib/prices/prices.ts).
create function private.card_price(patient bigint)
returns numeric language sql stable security definer set search_path = ''
as $$
  select coalesce(
    private.standard_price('card', case p.category::text
      when 'family' then 'Card (Family)' when 'antenatal' then 'Card (Antenatal)'
      else 'Card (Individual)' end),
    case when p.category::text = 'individual' then private.standard_price('card', 'Registration card') end)
  from public.patients p where p.id = patient;
$$;
revoke execute on function private.card_price(bigint) from public, anon, authenticated;

-- The checks on a bill's lines, the same for a new bill and a changed one.
create function private.check_bill_lines(lines jsonb, bill_note text)
returns void language plpgsql stable security definer set search_path = ''
as $$
begin
  if lines is null or jsonb_typeof(lines) <> 'array' or jsonb_array_length(lines) not between 1 and 40 then
    raise exception 'Add between 1 and 40 lines' using errcode = '22023';
  end if;
  if exists (
    select 1 from jsonb_array_elements(lines) line
    where coalesce(line ->> 'kind', '') not in (
            'professional_fee', 'nursing_fee', 'procedure_surgery', 'anaesthetics', 'oxygen',
            'phototherapy', 'blood_transfusion', 'delivery', 'episiotomy_repair',
            'bed_regular', 'bed_private', 'bed_vip', 'orals', 'injectable',
            'infusion_cannulation', 'consumables', 'antibiotics', 'take_home_drugs', 'others',
            'medicines_given', 'lab_tests',
            'procedure', 'operation', 'bed', 'consultation', 'dressing', 'catheter', 'other')
       or length(trim(coalesce(line ->> 'item', ''))) not between 2 and 120
       or coalesce((line ->> 'amount')::numeric, 0) <= 0
       or (line ->> 'amount')::numeric >= 100000000
  ) then
    raise exception 'Each line needs a kind, a name and an amount above 0' using errcode = '22023';
  end if;
  if bill_note is not null and length(bill_note) > 500 then
    raise exception 'The note is too long' using errcode = '22023';
  end if;
end;
$$;
revoke execute on function private.check_bill_lines(jsonb, text) from public, anon, authenticated;

-- Hold a bill, with every bill of its stay, in one order, so a payment, a
-- deposit, a discount and an edit wait for each other.
create function private.lock_bill(the_bill bigint)
returns public.bills language plpgsql security definer set search_path = ''
as $$
declare
  wanted public.bills;
begin
  perform 1 from public.bills b
  where b.id = the_bill
     or (b.admission_id is not null
         and b.admission_id = (select admission_id from public.bills where id = the_bill))
  order by b.id for update;
  select * into wanted from public.bills where id = the_bill;
  if not found then
    raise exception 'No such bill' using errcode = '22023';
  end if;
  return wanted;
end;
$$;
revoke execute on function private.lock_bill(bigint) from public, anon, authenticated;


-- ===== 4. What is owed counts the deposits on bills =====
-- Each is as it was, with only the deposits changed.
create or replace function private.bill_statement(patient bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  stay public.admissions;
  since timestamptz;
  medicines jsonb;
  prescriptions jsonb;
  labs jsonb;
  bills jsonb;
  billed numeric(12, 2);
  deposits numeric(12, 2);
  bills_paid numeric(12, 2);
  paid_apart numeric(12, 2);
begin
  if not ((select private.sets_prices()) or (select private.sees_money())) then
    raise exception 'Only the doctor, the matron, the Front Desk or the admin sees the bill' using errcode = '42501';
  end if;
  -- A look at what the patient took is written down, as every look is.
  insert into public.activity_log (actor_id, action, table_name, record_id, patient_id)
  values ((select auth.uid()), 'read', 'bill_statement', patient::text, patient);

  select * into stay from public.admissions where patient_id = patient and discharged_at is null;
  if not found then
    return jsonb_build_object('admitted', false);
  end if;

  -- Medicines: doses given after the last bill of this stay (or admission).
  select coalesce(max(medicines_until), stay.admitted_at) into since
  from public.bills where admission_id = stay.id and status <> 'voided';

  -- Every charted medicine with doses given (20261124200126): the price of
  -- a dose from the chart, else the drug's standard price, else none (the
  -- doctor types it). Not a medicine from a dispensed prescription: that is
  -- paid through the prescription.
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', m.id, 'medicine', m.medicine, 'doses', counted.n, 'dose_price', priced.price,
           'amount', counted.n * priced.price) order by m.medicine), '[]'::jsonb)
  into medicines
  from public.patient_medications m
  join lateral (
    select count(*) as n from public.medications_given g
    where g.medication_id = m.id and g.voided_at is null and g.not_given_reason is null
      and g.given_at > since
  ) counted on counted.n > 0
  left join lateral (
    select coalesce(m.dose_price,
                    (select pl.amount from public.price_list pl
                     where pl.kind = 'drug' and lower(trim(pl.item)) = lower(trim(m.medicine))
                     limit 1)) as price
  ) priced on true
  where m.patient_id = patient and m.voided_at is null and m.prescription_id is null;

  -- Prescriptions of the stay not on a bill: the payment if paid, else the
  -- doctor's prices.
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', p.id, 'at', p.prescribed_at, 'paid', p.payment_id is not null,
           'drugs', (select string_agg(concat_ws(' ', i.drug, i.strength), ', ')
                     from public.prescription_items i where i.prescription_id = p.id),
           'amount', coalesce((select pay.amount from public.payments pay
                               where pay.id = p.payment_id and pay.voided_at is null),
                              (select sum(i.price) from public.prescription_items i
                               where i.prescription_id = p.id)))
         order by p.prescribed_at), '[]'::jsonb)
  into prescriptions
  from public.prescriptions p
  where p.patient_id = patient and p.status <> 'voided' and p.prescribed_at >= stay.admitted_at
    and not exists (select 1 from public.bills b
                    where b.patient_id = patient and b.status <> 'voided'
                      and p.id = any (b.covers_prescriptions));

  -- Lab tests of the stay not on a bill, the same way.
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', r.id, 'at', r.requested_at, 'paid', r.payment_id is not null,
           'tests', array_to_string(r.tests, ', '),
           'amount', coalesce((select pay.amount from public.payments pay
                               where pay.id = r.payment_id and pay.voided_at is null),
                              (select sum(price.value::numeric)
                               from jsonb_each_text(coalesce(r.prices, '{}'::jsonb)) price)))
         order by r.requested_at), '[]'::jsonb)
  into labs
  from public.lab_requests r
  where r.patient_id = patient and r.status <> 'voided' and r.requested_at >= stay.admitted_at
    and not exists (select 1 from public.bills b
                    where b.patient_id = patient and b.status <> 'voided'
                      and r.id = any (b.covers_labs));

  -- The bills of this stay.
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', b.id, 'at', b.created_at, 'status', b.status,
           'total', private.bill_total(b.id))
         order by b.created_at), '[]'::jsonb),
         coalesce(sum(private.bill_total(b.id)), 0)
  into bills, billed
  from public.bills b
  where b.admission_id = stay.id and b.status <> 'voided';

  -- Paid since admission: deposits, bills, and covered prescriptions and lab
  -- tests paid on their own (a bill's own payment is counted once, as a bill).
  select coalesce(sum(amount), 0) into deposits
  from public.payments
  where patient_id = patient and purpose = 'deposit' and voided_at is null
    and ((for_bill is null and received_at >= stay.admitted_at)
         or for_bill in (select b.id from public.bills b where b.admission_id = stay.id));

  select coalesce(sum(pay.amount), 0) into bills_paid
  from public.bills b join public.payments pay on pay.id = b.payment_id
  where b.admission_id = stay.id and b.status = 'paid' and pay.voided_at is null;

  select coalesce(sum(pay.amount), 0) into paid_apart
  from public.payments pay
  where pay.voided_at is null and pay.purpose not in ('bill', 'deposit')
    and (pay.id in (select p.payment_id from public.prescriptions p, public.bills b
                    where b.admission_id = stay.id and b.status <> 'voided'
                      and p.id = any (b.covers_prescriptions))
      or pay.id in (select r.payment_id from public.lab_requests r, public.bills b
                    where b.admission_id = stay.id and b.status <> 'voided'
                      and r.id = any (b.covers_labs)));

  return jsonb_build_object(
    'admitted', true,
    'admission_id', stay.id,
    'admitted_at', stay.admitted_at,
    'medicines', medicines,
    'prescriptions', prescriptions,
    'labs', labs,
    'bills', bills,
    'billed', billed,
    'deposits', deposits,
    'paid', deposits + bills_paid + paid_apart,
    'balance', billed - (deposits + bills_paid + paid_apart)
  );
end;
$$;

create or replace function private.admission_balance(stay_id bigint)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  stay public.admissions;
  billed numeric(12, 2);
  deposits numeric(12, 2);
  bills_paid numeric(12, 2);
  paid_apart numeric(12, 2);
begin
  select * into stay from public.admissions where id = stay_id;
  if not found then
    return null;
  end if;
  select coalesce(sum(private.bill_total(b.id)), 0)
  into billed
  from public.bills b where b.admission_id = stay.id and b.status <> 'voided';

  select coalesce(sum(amount), 0) into deposits
  from public.payments
  where patient_id = stay.patient_id and purpose = 'deposit' and voided_at is null
    and ((for_bill is null and received_at >= stay.admitted_at
          and (stay.discharged_at is null or received_at <= stay.discharged_at))
         or for_bill in (select b.id from public.bills b where b.admission_id = stay.id));

  select coalesce(sum(pay.amount), 0) into bills_paid
  from public.bills b join public.payments pay on pay.id = b.payment_id
  where b.admission_id = stay.id and b.status = 'paid' and pay.voided_at is null;

  select coalesce(sum(pay.amount), 0) into paid_apart
  from public.payments pay
  where pay.voided_at is null and pay.purpose not in ('bill', 'deposit')
    and (pay.id in (select p.payment_id from public.prescriptions p, public.bills b
                    where b.admission_id = stay.id and b.status <> 'voided'
                      and p.id = any (b.covers_prescriptions))
      or pay.id in (select r.payment_id from public.lab_requests r, public.bills b
                    where b.admission_id = stay.id and b.status <> 'voided'
                      and r.id = any (b.covers_labs)));
  return billed - (deposits + bills_paid + paid_apart);
end;
$$;

create or replace function private.debt_items()
 RETURNS TABLE(patient_id bigint, kind text, item_id bigint, at timestamp with time zone, words text, amount numeric)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $$
  select b.patient_id, 'bill'::text, b.id, b.created_at,
         coalesce(b.note, 'Bill') as words,
         coalesce(private.bill_total(b.id), 0) - b.deposited as amount
  from public.bills b
  where b.status = 'awaiting_payment' and b.admission_id is null
    and b.created_at < now() - interval '1 day'
    and not exists (select 1 from public.admissions o where o.patient_id = b.patient_id and o.discharged_at is null)
    and not exists (select 1 from public.debt_writeoffs w where b.id = any (w.bills))
  union all
  select p.patient_id, 'prescription'::text, p.id, p.prescribed_at,
         coalesce((select string_agg(concat_ws(' ', i.drug, i.strength), ', ')
                   from public.prescription_items i where i.prescription_id = p.id), 'Prescription') as words,
         coalesce((select sum(i.price) from public.prescription_items i where i.prescription_id = p.id), 0) as amount
  from public.prescriptions p
  where p.status = 'awaiting_payment' and p.prescribed_at < now() - interval '1 day'
    and not exists (select 1 from public.admissions o where o.patient_id = p.patient_id and o.discharged_at is null)
    and not exists (select 1 from public.bills b where b.status <> 'voided' and p.id = any (b.covers_prescriptions))
    and not exists (select 1 from public.debt_writeoffs w where p.id = any (w.prescriptions))
  union all
  select r.patient_id, 'lab'::text, r.id, r.requested_at,
         array_to_string(r.tests, ', ') as words,
         coalesce((select sum(v.value::numeric) from jsonb_each_text(coalesce(r.prices, '{}'::jsonb)) v), 0) as amount
  from public.lab_requests r
  where r.status = 'awaiting_payment' and r.requested_at < now() - interval '1 day'
    and not exists (select 1 from public.admissions o where o.patient_id = r.patient_id and o.discharged_at is null)
    and not exists (select 1 from public.bills b where b.status <> 'voided' and r.id = any (b.covers_labs))
    and not exists (select 1 from public.debt_writeoffs w where r.id = any (w.labs));
$$;

-- What is left to pay: the stay's balance, or the bill less its discount and
-- its deposits. Never below 0.
create function private.bill_left(the_bill bigint)
returns numeric language sql stable security definer set search_path = ''
as $$
  select greatest(case when b.admission_id is not null then private.admission_balance(b.admission_id)
                       else private.bill_total(b.id) - b.deposited end, 0)
  from public.bills b where b.id = the_bill;
$$;
revoke execute on function private.bill_left(bigint) from public, anon, authenticated;

-- For the payment form: what is left on this bill now.
create function private.bill_to_pay(bill bigint)
returns numeric language plpgsql stable security definer set search_path = ''
as $$
begin
  if not (select private.can_take_payment()) then
    raise exception 'Only the Front Desk can record payments' using errcode = '42501';
  end if;
  return private.bill_left(bill);
end;
$$;
create function public.bill_to_pay(bill bigint)
returns numeric language sql set search_path = ''
as $$ select private.bill_to_pay(bill); $$;
revoke execute on function public.bill_to_pay(bigint) from public, anon;
grant  execute on function public.bill_to_pay(bigint) to authenticated;
revoke execute on function private.bill_to_pay(bigint) from public, anon;
grant  execute on function private.bill_to_pay(bigint) to authenticated;

-- Nothing left to pay: the bill is paid. While the patient is in, the bills
-- close at discharge, as before. The deposit stands as the payment of the
-- stay's drugs and tests; the bill keeps no payment of its own, or the deposit
-- would count twice.
create function private.close_if_covered(the_bill bigint)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  wanted public.bills;
  last_payment bigint;
begin
  select * into wanted from public.bills where id = the_bill;
  if private.bill_left(the_bill) > 0 then
    return;
  end if;
  if wanted.admission_id is null then
    update public.bills set status = 'paid' where id = the_bill and status = 'awaiting_payment';
    return;
  end if;
  if exists (select 1 from public.admissions where id = wanted.admission_id and discharged_at is null) then
    return;
  end if;
  select pay.id into last_payment
  from public.payments pay
  where pay.voided_at is null
    and (pay.for_bill in (select b.id from public.bills b where b.admission_id = wanted.admission_id)
         or pay.id in (select b.payment_id from public.bills b where b.admission_id = wanted.admission_id))
  order by pay.received_at desc, pay.id desc limit 1;
  update public.prescriptions
     set payment_id = last_payment,
         status = case when status = 'awaiting_payment' then 'awaiting_dispense'::public.prescription_status else status end
   where last_payment is not null and payment_id is null and status <> 'voided'
     and id in (select unnest(b.covers_prescriptions) from public.bills b
                where b.admission_id = wanted.admission_id and b.status = 'awaiting_payment');
  update public.lab_requests
     set payment_id = last_payment,
         status = case when status = 'awaiting_payment' then 'awaiting_test'::public.lab_status else status end
   where last_payment is not null and payment_id is null and status <> 'voided'
     and id in (select unnest(b.covers_labs) from public.bills b
                where b.admission_id = wanted.admission_id and b.status = 'awaiting_payment');
  update public.bills set status = 'paid'
   where admission_id = wanted.admission_id and status = 'awaiting_payment';
end;
$$;
revoke execute on function private.close_if_covered(bigint) from public, anon, authenticated;


-- ===== 5. Paying a bill: exactly what is left =====
-- The lines on the payment are written here from the bill, never from the
-- screen. The screen's total must be the amount left, or nothing is recorded.
create or replace function private.pay_bill(bill bigint, lines jsonb, paid_by public.payment_mode)
returns text language plpgsql security definer set search_path = ''
as $$
declare
  wanted public.bills;
  due numeric(12, 2);
  typed numeric(12, 2);
  own_lines jsonb;
  new_payment bigint;
begin
  if not (select private.can_take_payment()) then
    raise exception 'Only the Front Desk can record payments' using errcode = '42501';
  end if;
  wanted := private.lock_bill(bill);
  if wanted.status = 'voided' then
    return 'voided';
  end if;
  if wanted.status = 'paid' then
    return 'already_paid';
  end if;
  due := private.bill_left(bill);
  select sum(round((line ->> 'amount')::numeric, 2)) into typed from jsonb_array_elements(lines) line;
  if due <= 0 or typed is distinct from due then
    return 'changed';
  end if;

  if wanted.admission_id is not null or wanted.deposited > 0 then
    own_lines := jsonb_build_array(jsonb_build_object('label', 'Balance', 'amount', due));
  elsif wanted.discount > 0 then
    own_lines := jsonb_build_array(jsonb_build_object('label', 'After the discount', 'amount', due));
  else
    select jsonb_agg(jsonb_build_object('label', l.item, 'amount', l.amount) order by l.id)
    into own_lines from public.bill_lines l where l.bill_id = bill;
  end if;
  new_payment := private.record_payment_lines(wanted.patient_id, 'bill'::public.payment_purpose, own_lines, paid_by);
  update public.bills set status = 'paid', payment_id = new_payment where id = bill;

  -- Covered and still unpaid: paid now. Waiting for payment moves on, as
  -- pay_prescription and pay_lab_request_lines do.
  update public.prescriptions
     set payment_id = new_payment,
         status = case when status = 'awaiting_payment' then 'awaiting_dispense'::public.prescription_status else status end
   where id = any (wanted.covers_prescriptions) and payment_id is null and status <> 'voided';
  update public.lab_requests
     set payment_id = new_payment,
         status = case when status = 'awaiting_payment' then 'awaiting_test'::public.lab_status else status end
   where id = any (wanted.covers_labs) and payment_id is null and status <> 'voided';
  -- A patient already home: the stay's other bills are covered too.
  perform private.close_if_covered(bill);
  return 'paid';
end;
$$;

create or replace function private.pay_bill_if_same(bill bigint, lines jsonb, paid_by public.payment_mode, amount_due numeric)
returns text language plpgsql security definer set search_path = ''
as $$
declare
  wanted public.bills;
begin
  if not (select private.can_take_payment()) then
    raise exception 'Only the Front Desk can record payments' using errcode = '42501';
  end if;
  wanted := private.lock_bill(bill);
  if wanted.status = 'awaiting_payment'
     and (amount_due is null or private.bill_left(bill) <> round(amount_due, 2)) then
    return 'changed';
  end if;
  return private.pay_bill(bill, lines, paid_by);
end;
$$;


-- ===== 6. A deposit on a bill =====
create function private.take_bill_deposit(bill bigint, amount numeric, paid_by public.payment_mode)
returns text language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  wanted public.bills;
  given numeric(12, 2) := round(amount, 2);
  still_in boolean;
  new_payment bigint;
begin
  if not (select private.can_take_payment()) then
    raise exception 'Only the Front Desk can record payments' using errcode = '42501';
  end if;
  if given is null or given <= 0 or given >= 100000000 then
    raise exception 'Type the deposit in naira' using errcode = '22023';
  end if;
  -- Held until this is saved, so a second tap waits here and finds the first.
  wanted := private.lock_bill(bill);
  if wanted.status = 'voided' then
    return 'voided';
  end if;
  if wanted.status = 'paid' then
    return 'already_paid';
  end if;
  still_in := exists (select 1 from public.admissions a
                      where a.id = wanted.admission_id and a.discharged_at is null);
  if exists (
    select 1 from public.payments p
    where p.patient_id = wanted.patient_id and p.received_by = me and p.purpose = 'deposit'
      and p.amount = given and p.mode = paid_by and p.voided_at is null
      and p.for_bill is not distinct from (case when still_in then null else bill end)
      and p.received_at > now() - interval '3 minutes'
  ) then
    return 'already_taken';
  end if;
  -- The whole amount left is a payment, not a deposit.
  if given >= private.bill_left(bill) then
    return 'covers_it';
  end if;
  new_payment := private.record_payment_lines(
    wanted.patient_id, 'deposit'::public.payment_purpose,
    jsonb_build_array(jsonb_build_object('label', 'Deposit', 'amount', given)), paid_by);
  -- A patient who is in: the deposit is the stay's, as it always was.
  if not still_in then
    update public.payments set for_bill = bill where id = new_payment;
    update public.bills set deposited = deposited + given where id = bill;
  end if;
  return 'taken';
end;
$$;
create function public.take_bill_deposit(bill bigint, amount numeric, paid_by public.payment_mode)
returns text language sql set search_path = ''
as $$ select private.take_bill_deposit(bill, amount, paid_by); $$;
revoke execute on function public.take_bill_deposit(bigint, numeric, public.payment_mode) from public, anon;
grant  execute on function public.take_bill_deposit(bigint, numeric, public.payment_mode) to authenticated;
revoke execute on function private.take_bill_deposit(bigint, numeric, public.payment_mode) from public, anon;
grant  execute on function private.take_bill_deposit(bigint, numeric, public.payment_mode) to authenticated;


-- ===== 7. Preparing a bill, with its discount =====
create function private.add_bill(patient bigint, lines jsonb, bill_note text, discount numeric)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  me uuid := (select auth.uid());
  total numeric(12, 2);
  new_bill bigint;
  given numeric(12, 2) := round(coalesce(discount, 0), 2);
  stay public.admissions;
  -- Which of the stay's lines the doctor kept on this bill (request 245).
  has_medicines boolean;
  has_take_home boolean;
  has_labs boolean;
begin
  if not (select private.sets_prices()) then
    raise exception 'Only a doctor or the matron adds a bill' using errcode = '42501';
  end if;
  perform private.check_bill_lines(lines, bill_note);
  if not exists (select 1 from public.patients where id = patient and voided_at is null) then
    raise exception 'No such patient' using errcode = '22023';
  end if;

  select sum(round((line ->> 'amount')::numeric, 2)) into total from jsonb_array_elements(lines) line;
  if given < 0 or given >= total then
    raise exception 'The discount must be less than the total' using errcode = '22023';
  end if;

  -- Two taps at the same moment wait here for each other; the second finds
  -- the first and is refused.
  perform pg_advisory_xact_lock(hashtext('bill:' || me::text || ':' || patient::text));
  if exists (
    select 1 from public.bills b
    where b.created_by = me
      and b.patient_id = patient
      and b.created_at > now() - interval '30 seconds'
      and (select sum(l.amount) from public.bill_lines l where l.bill_id = b.id) = total
  ) then
    return 'already_sent';
  end if;

  select * into stay from public.admissions where patient_id = patient and discharged_at is null;
  select bool_or(line ->> 'kind' = 'medicines_given'),
         bool_or(line ->> 'kind' = 'take_home_drugs'),
         bool_or(line ->> 'kind' = 'lab_tests')
    into has_medicines, has_take_home, has_labs
  from jsonb_array_elements(lines) line;

  insert into public.bills (patient_id, note, created_by, admission_id, medicines_until,
                            covers_prescriptions, covers_labs,
                            discount, discount_by, discount_at)
  values (
    patient, nullif(trim(bill_note), ''), me, stay.id,
    -- Only with a Medicines given line: else the doses stay for the next bill.
    case when stay.id is not null and has_medicines then now() end,
    -- An inpatient's prescriptions and lab tests of this stay, not on a bill yet.
    coalesce((select array_agg(p.id) from public.prescriptions p
              where stay.id is not null and has_take_home and p.patient_id = patient and p.status <> 'voided'
                and p.prescribed_at >= stay.admitted_at
                and not exists (select 1 from public.bills b
                                where b.patient_id = patient and b.status <> 'voided'
                                  and p.id = any (b.covers_prescriptions))), '{}'),
    coalesce((select array_agg(r.id) from public.lab_requests r
              where stay.id is not null and has_labs and r.patient_id = patient and r.status <> 'voided'
                and r.requested_at >= stay.admitted_at
                and not exists (select 1 from public.bills b
                                where b.patient_id = patient and b.status <> 'voided'
                                  and r.id = any (b.covers_labs))), '{}'),
    given, case when given > 0 then me end, case when given > 0 then now() end
  )
  returning id into new_bill;

  insert into public.bill_lines (bill_id, kind, item, amount)
  select new_bill, line ->> 'kind', trim(line ->> 'item'), round((line ->> 'amount')::numeric, 2)
  from jsonb_array_elements(lines) line;

  -- This person's price for next time (request 235); not for the lines
  -- worked out from the stay.
  insert into public.my_prices (staff_id, kind, item, amount)
  select me, 'procedure', lower(trim(line ->> 'item')), round((line ->> 'amount')::numeric, 2)
  from jsonb_array_elements(lines) line
  where line ->> 'kind' not in ('medicines_given', 'lab_tests', 'take_home_drugs')
  on conflict (staff_id, kind, item) do update set amount = excluded.amount, updated_at = now();

  return 'sent';
end;
$$;

create function public.add_bill(patient bigint, lines jsonb, bill_note text, discount numeric)
returns text language sql set search_path = ''
as $$ select private.add_bill(patient, lines, bill_note, discount); $$;
revoke execute on function public.add_bill(bigint, jsonb, text, numeric) from public, anon;
grant  execute on function public.add_bill(bigint, jsonb, text, numeric) to authenticated;
revoke execute on function private.add_bill(bigint, jsonb, text, numeric) from public, anon;
grant  execute on function private.add_bill(bigint, jsonb, text, numeric) to authenticated;

-- The one without a discount, which an open older screen still calls.
create or replace function private.add_bill(patient bigint, lines jsonb, bill_note text)
returns text language sql security definer set search_path = ''
as $$ select private.add_bill(patient, lines, bill_note, 0); $$;


-- ===== 8. A discount: the bill's maker, or an admin =====
create or replace function private.set_bill_discount(bill bigint, amount numeric)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  me uuid := (select auth.uid());
  wanted public.bills;
  gross numeric(12, 2);
  given numeric(12, 2) := round(coalesce(amount, 0), 2);
begin
  wanted := private.lock_bill(bill);
  if not (select private.may_change_bill(wanted.created_by)) then
    raise exception 'Only an admin, or the person who made the bill, gives a discount' using errcode = '42501';
  end if;
  if wanted.status = 'paid' then
    return 'already_paid';
  end if;
  if wanted.status = 'voided' then
    return 'voided';
  end if;
  select coalesce(sum(l.amount), 0) into gross from public.bill_lines l where l.bill_id = bill;
  if given < 0 or given >= gross then
    raise exception 'The discount must be less than the total' using errcode = '22023';
  end if;
  if wanted.admission_id is null and gross - given < wanted.deposited then
    return 'below_deposit';
  end if;
  update public.bills
     set discount = given,
         discount_by = case when given = 0 then null else me end,
         discount_at = case when given = 0 then null else now() end
   where id = bill;
  perform private.close_if_covered(bill);
  return 'saved';
end;
$$;


-- ===== 9. Changing a bill before it is paid =====
create function private.edit_bill(bill bigint, lines jsonb, bill_note text, discount numeric)
returns text language plpgsql security definer set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  wanted public.bills;
  before jsonb;
  total numeric(12, 2);
  given numeric(12, 2) := round(coalesce(discount, 0), 2);
begin
  wanted := private.lock_bill(bill);
  if not (select private.may_change_bill(wanted.created_by)) then
    raise exception 'Only an admin, or the person who made the bill, changes it' using errcode = '42501';
  end if;
  if wanted.status = 'paid' then
    return 'already_paid';
  end if;
  if wanted.status = 'voided' then
    return 'voided';
  end if;
  perform private.check_bill_lines(lines, bill_note);
  -- The lines worked out from the stay come only with a new bill.
  if exists (
    select 1 from jsonb_array_elements(lines) line
    where line ->> 'kind' in ('medicines_given', 'take_home_drugs', 'lab_tests')
      and not exists (select 1 from public.bill_lines l where l.bill_id = bill and l.kind = line ->> 'kind')
      and wanted.admission_id is not null
  ) then
    raise exception 'That line comes only with a new bill' using errcode = '22023';
  end if;
  select sum(round((line ->> 'amount')::numeric, 2)) into total from jsonb_array_elements(lines) line;
  if given < 0 or given >= total then
    raise exception 'The discount must be less than the total' using errcode = '22023';
  end if;
  if wanted.admission_id is null and total - given < wanted.deposited then
    return 'below_deposit';
  end if;

  select jsonb_agg(jsonb_build_object('kind', l.kind, 'item', l.item, 'amount', l.amount) order by l.id)
  into before from public.bill_lines l where l.bill_id = bill;
  -- Nothing changed (a second tap too): nothing is written.
  if before = (select jsonb_agg(jsonb_build_object('kind', line ->> 'kind', 'item', trim(line ->> 'item'),
                                                   'amount', round((line ->> 'amount')::numeric, 2)) order by place)
               from jsonb_array_elements(lines) with ordinality as given_lines(line, place))
     and wanted.discount = given
     and wanted.note is not distinct from nullif(trim(bill_note), '') then
    return 'saved';
  end if;

  insert into public.bill_edits (bill_id, edited_by, lines_before, note_before, discount_before)
  values (bill, me, before, wanted.note, wanted.discount);
  delete from public.bill_lines where bill_id = bill;
  insert into public.bill_lines (bill_id, kind, item, amount)
  select bill, line ->> 'kind', trim(line ->> 'item'), round((line ->> 'amount')::numeric, 2)
  from jsonb_array_elements(lines) with ordinality as given_lines(line, place) order by place;
  update public.bills b
     set note = nullif(trim(bill_note), ''),
         discount = given,
         discount_by = case when given = 0 then null when given = wanted.discount then b.discount_by else me end,
         discount_at = case when given = 0 then null when given = wanted.discount then b.discount_at else now() end,
         -- A stay's line taken off: its doses, drugs or tests wait for the
         -- next bill again.
         medicines_until = case when exists (select 1 from public.bill_lines l where l.bill_id = bill and l.kind = 'medicines_given')
                                then b.medicines_until end,
         covers_prescriptions = case when exists (select 1 from public.bill_lines l where l.bill_id = bill and l.kind = 'take_home_drugs')
                                     then b.covers_prescriptions else '{}' end,
         covers_labs = case when exists (select 1 from public.bill_lines l where l.bill_id = bill and l.kind = 'lab_tests')
                            then b.covers_labs else '{}' end
   where b.id = bill;
  perform private.close_if_covered(bill);
  return 'saved';
end;
$$;
create function public.edit_bill(bill bigint, lines jsonb, bill_note text, discount numeric)
returns text language sql set search_path = ''
as $$ select private.edit_bill(bill, lines, bill_note, discount); $$;
revoke execute on function public.edit_bill(bigint, jsonb, text, numeric) from public, anon;
grant  execute on function public.edit_bill(bigint, jsonb, text, numeric) to authenticated;
revoke execute on function private.edit_bill(bigint, jsonb, text, numeric) from public, anon;
grant  execute on function private.edit_bill(bigint, jsonb, text, numeric) to authenticated;

-- Cancelling: not once a deposit is on it.
create or replace function private.void_bill(bill bigint)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  me uuid := (select auth.uid());
  wanted public.bills;
begin
  select * into wanted from public.bills where id = bill for update;
  if not found then
    raise exception 'No such bill' using errcode = '22023';
  end if;
  if wanted.created_by <> me or not (select private.is_active_staff()) then
    raise exception 'Only the person who made a bill can void it' using errcode = '42501';
  end if;
  if wanted.status = 'paid' then
    return 'already_paid';
  end if;
  -- Money is already taken against it: it cannot vanish with the bill.
  if wanted.status = 'awaiting_payment' and wanted.deposited > 0 then
    return 'has_deposit';
  end if;
  if wanted.status = 'awaiting_payment' then
    update public.bills set status = 'voided', voided_by = me, voided_at = now() where id = bill;
  end if;
  return 'voided';
end;
$$;


-- ===== 10. Standard prices are the admin's =====
create or replace function private.make_standard_prices(prices jsonb)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  me uuid := (select auth.uid());
  changed integer;
begin
  if not (select private.is_admin()) then
    raise exception 'Only an admin sets standard prices' using errcode = '42501';
  end if;
  if jsonb_typeof(prices) <> 'array' or jsonb_array_length(prices) not between 1 and 40 then
    raise exception 'Choose between 1 and 40 prices' using errcode = '22023';
  end if;
  if exists (
    select 1 from jsonb_array_elements(prices) price
    where coalesce(price ->> 'kind', '') not in ('drug', 'lab_test', 'procedure')
       or length(trim(coalesce(price ->> 'item', ''))) not between 2 and 120
       or coalesce((price ->> 'amount')::numeric, 0) <= 0
       or (price ->> 'amount')::numeric >= 100000000
  ) then
    raise exception 'Each price needs a drug, test or procedure and an amount above 0' using errcode = '22023';
  end if;

  insert into public.price_list (kind, item, amount, updated_by)
  select price ->> 'kind', trim(price ->> 'item'), round((price ->> 'amount')::numeric, 2), me
  from jsonb_array_elements(prices) price
  on conflict (kind, lower(trim(item))) do update
    set amount = excluded.amount, updated_by = me, updated_at = now()
    where public.price_list.amount is distinct from excluded.amount;
  get diagnostics changed = row_count;
  return changed;
end;
$$;

-- The Laboratory's proposals no longer become standard after 72 hours: they
-- wait for the admin. The backup job still calls this, and it does nothing.
create or replace function private.apply_due_prices()
returns integer language sql security definer set search_path = ''
as $$ select 0; $$;


-- ===== 11. The Front Desk takes a set price as it is =====
-- Each is as it was, with one check added. An admin may still change it.
create or replace function private.pay_lab_request_lines(request bigint, lines jsonb, paid_by payment_mode)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  wanted public.lab_requests;
  new_payment bigint;
begin
  if not (select private.can_take_payment()) then
    raise exception 'Only the Front Desk can record payments' using errcode = '42501';
  end if;
  select * into wanted from public.lab_requests where id = request for update;
  if not found then
    raise exception 'No such lab request' using errcode = '22023';
  end if;
  if wanted.payment_id is not null or wanted.status = 'voided' then
    return 'already_paid';
  end if;
  -- A price the doctor set, or an admin's standard price, is taken as it is.
  if not (select private.is_admin()) and (
    jsonb_array_length(lines) > cardinality(wanted.tests)
    or exists (
      select 1
      from unnest(wanted.tests) with ordinality as asked(test, place)
      cross join lateral (
        select coalesce((wanted.prices ->> asked.test)::numeric,
                        private.standard_price('lab_test', asked.test)) as amount
      ) fixed
      where fixed.amount is not null
        and fixed.amount is distinct from round((lines -> (asked.place - 1)::integer ->> 'amount')::numeric, 2)
    )
  ) then
    return 'price_set';
  end if;
  new_payment := private.record_payment_lines(wanted.patient_id, 'lab_test', lines, paid_by);
  if wanted.status = 'awaiting_payment' then
    -- Waiting for payment: now the Lab may take the sample.
    update public.lab_requests set status = 'awaiting_test', payment_id = new_payment where id = request;
  else
    -- Sent straight to the Lab: only the money is recorded.
    update public.lab_requests set payment_id = new_payment where id = request;
  end if;
  return 'paid';
end;
$$;

create or replace function private.pay_lab_request(request bigint, amount_paid numeric, paid_by payment_mode)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  wanted public.lab_requests;
  new_payment bigint;
begin
  if not (select private.can_take_payment()) then
    raise exception 'Only the Front Desk can record payments' using errcode = '42501';
  end if;
  if amount_paid is null or amount_paid <= 0 or amount_paid >= 100000000 then
    raise exception 'Type the amount paid in naira' using errcode = '22023';
  end if;

  select * into wanted from public.lab_requests where id = request for update;
  if not found then
    raise exception 'No such lab request' using errcode = '22023';
  end if;
  if wanted.status <> 'awaiting_payment' then
    return 'already_paid';
  end if;

  -- One total for several tests cannot show each set price was kept.
  if not (select private.is_admin()) and exists (
    select 1 from unnest(wanted.tests) test
    where coalesce((wanted.prices ->> test)::numeric, private.standard_price('lab_test', test)) is not null
  ) then
    return 'price_set';
  end if;

  insert into public.payments (patient_id, amount, purpose, mode, description)
  values (wanted.patient_id, round(amount_paid, 2), 'lab_test', paid_by,
          'Lab: ' || array_to_string(wanted.tests, ', '))
  returning id into new_payment;

  update public.lab_requests
  set status = 'awaiting_test', payment_id = new_payment
  where id = request;
  return 'paid';
end;
$$;

create or replace function private.pay_prescription(prescription bigint, lines jsonb, paid_by payment_mode)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  wanted public.prescriptions;
  new_payment bigint;
begin
  if not (select private.can_take_payment()) then
    raise exception 'Only the Front Desk can record payments' using errcode = '42501';
  end if;
  select * into wanted from public.prescriptions where id = prescription for update;
  if not found then
    raise exception 'No such prescription' using errcode = '22023';
  end if;
  if wanted.payment_id is not null or wanted.status = 'voided' then
    return 'already_paid';
  end if;
  -- A price the doctor set, or an admin's standard price, is taken as it is.
  -- The lines come in the order of the drugs.
  if not (select private.is_admin()) and (
    jsonb_array_length(lines) > (select count(*) from public.prescription_items i
                                     where i.prescription_id = prescription)
    or exists (
      select 1
      from (select i.*, row_number() over (order by i.id) as place
            from public.prescription_items i where i.prescription_id = prescription) item
      cross join lateral (
        select coalesce(item.price,
                        private.standard_price('drug', concat_ws(' ', trim(item.drug), nullif(trim(item.strength), '')))) as amount
      ) fixed
      where fixed.amount is not null
        and fixed.amount is distinct from round((lines -> (item.place - 1)::integer ->> 'amount')::numeric, 2)
    )
  ) then
    return 'price_set';
  end if;
  new_payment := private.record_payment_lines(wanted.patient_id, 'drugs', lines, paid_by);
  if wanted.status = 'awaiting_payment' then
    -- Waiting for payment: now the Pharmacy may dispense.
    update public.prescriptions set status = 'awaiting_dispense', payment_id = new_payment
    where id = prescription;
  else
    -- Sent straight to the Pharmacy: only the money is recorded.
    update public.prescriptions set payment_id = new_payment where id = prescription;
  end if;
  return 'paid';
end;
$$;

create or replace function private.take_payment(patient bigint, what payment_purpose, lines jsonb, paid_by payment_mode)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  total numeric(12, 2);
  wanted text;
  earlier bigint;
begin
  if not (select private.can_take_payment()) then
    raise exception 'Only the Front Desk can record payments' using errcode = '42501';
  end if;
  if not exists (select 1 from public.patients where id = patient and voided_at is null) then
    raise exception 'No such patient' using errcode = '22023';
  end if;
  if jsonb_typeof(lines) <> 'array' then
    raise exception 'Type a price for each line' using errcode = '22023';
  end if;

  -- A standard price is an admin's to change (request 365).
  if not (select private.is_admin()) and exists (
    select 1
    from jsonb_array_elements(lines) line
    cross join lateral (
      select case
        when what = 'lab_test' then private.standard_price('lab_test', line ->> 'label')
        when what = 'drugs' then null
        when what = 'consultation' then private.standard_price('consultation', line ->> 'label')
        when what = 'registration_card' and lower(trim(line ->> 'label')) in ('registration card', 'card')
          then private.card_price(patient)
      end as amount
    ) fixed
    where fixed.amount is not null
      and fixed.amount is distinct from round((line ->> 'amount')::numeric, 2)
  ) then
    raise exception 'Only an admin changes a standard price' using errcode = '22023';
  end if;

  -- Two taps at the same moment wait here for each other.
  perform pg_advisory_xact_lock(hashtext('take_payment:' || auth.uid()::text || ':' || patient));

  -- The same lines, purpose and mode for this patient by this person in the
  -- last 3 minutes: that payment, not a second one.
  select coalesce(sum(round((line ->> 'amount')::numeric, 2)), 0) into total
  from jsonb_array_elements(lines) line;
  select string_agg(trim(line ->> 'label') || '=' || round((line ->> 'amount')::numeric, 2), '|' order by trim(line ->> 'label'))
    into wanted from jsonb_array_elements(lines) line;
  select p.id into earlier
  from public.payments p
  where p.patient_id = patient
    and p.received_by = auth.uid()
    and p.purpose = what
    and p.mode = paid_by
    -- (The lines below already compare every amount; this is a quick
    -- first filter on the total.)
    and p.amount = total
    and p.voided_at is null
    and p.received_at > now() - interval '3 minutes'
    and (select string_agg(l.label || '=' || l.amount, '|' order by l.label)
           from public.payment_lines l where l.payment_id = p.id) = wanted
  order by p.received_at desc
  limit 1;
  if earlier is not null then
    return earlier;
  end if;

  return private.record_payment_lines(patient, what, lines, paid_by);
end;
$$;
