-- =============================================================================
-- 20261221191949_bill_discount.sql: a discount on a bill (request 356).
--
-- What this is: an admin can take an amount off a bill that is waiting for
-- payment, and put it back to the full amount by clearing it. The bill's
-- lines stay as the doctor wrote them. The amount to pay is the lines less
-- the discount, and every place that adds up what a stay or a patient owes
-- uses that.
--
-- Why: Anthony, 2026-12-21: "after we send them the bill, when the patient
-- comes and begs, we now remove something for them... there should be a place
-- where we can put the discount... the Front Desk should see the discount and
-- only collect what remains... Anyone with admin access can give a discount.
-- Front desk cannot... it doesn't have to be a debt... Discount must be less
-- than the total amount." Today a ₦45,000 bill paid with ₦40,000 shows a
-- balance of ₦5,000, and he writes off the debt to discharge. His yes to the
-- batch: 2026-12-21.
--
-- Rules:
--   - Only an admin sets or clears a discount (private.is_admin).
--   - Only on a bill waiting for payment (never paid, never cancelled).
--   - The discount is above 0 and below the total of the lines. 0 or empty
--     clears it. Rounded to 2 places.
--   - Reading it: everybody who reads bills already does.
--   - Every change is in the activity log, with who and when.
--
-- Never: let anybody but an admin change a discount, or a discount equal to
-- or above the total, or change a paid or cancelled bill.
-- =============================================================================


-- ===== 1. The columns =====
alter table public.bills
  add column discount    numeric(12, 2) not null default 0 check (discount >= 0),
  add column discount_by uuid references public.staff (id),
  add column discount_at timestamptz;


-- ===== 2. What a bill comes to: the lines less the discount =====
create function private.bill_total(the_bill bigint)
returns numeric
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select sum(l.amount) from public.bill_lines l where l.bill_id = the_bill), 0)
         - coalesce((select b.discount from public.bills b where b.id = the_bill), 0);
$$;
revoke execute on function private.bill_total(bigint) from public, anon, authenticated;


-- ===== 3. The admin's door =====
create function private.set_bill_discount(bill bigint, amount numeric)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  wanted public.bills;
  gross numeric(12, 2);
  given numeric(12, 2) := round(coalesce(amount, 0), 2);
begin
  if not (select private.is_admin()) then
    raise exception 'Only an admin gives a discount' using errcode = '42501';
  end if;
  select * into wanted from public.bills where id = bill for update;
  if not found then
    raise exception 'No such bill' using errcode = '22023';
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
  update public.bills
     set discount = given,
         discount_by = case when given = 0 then null else me end,
         discount_at = case when given = 0 then null else now() end
   where id = bill;
  return 'saved';
end;
$$;
revoke execute on function private.set_bill_discount(bigint, numeric) from public, anon;
grant  execute on function private.set_bill_discount(bigint, numeric) to authenticated;

create function public.set_bill_discount(bill bigint, amount numeric)
returns text language sql set search_path = ''
as $$ select private.set_bill_discount(bill, amount); $$;
revoke execute on function public.set_bill_discount(bigint, numeric) from public, anon;
grant  execute on function public.set_bill_discount(bigint, numeric) to authenticated;


-- ===== 4. Everything that adds up what is owed uses the discount =====
-- Each function below is the same as in the migration it came from
-- (bill_statement: 20261124200126; admission_balance, debt_items and
-- debt_detail: 20261202101207), with the sum of the bill's lines replaced by
-- private.bill_total.

create or replace function private.bill_statement(patient bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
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
  if not ((select private.sets_prices()) or (select private.can_take_payment())) then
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
    and received_at >= stay.admitted_at;

  select coalesce(sum(pay.amount), 0) into bills_paid
  from public.bills b join public.payments pay on pay.id = b.payment_id
  where b.admission_id = stay.id and b.status = 'paid' and pay.voided_at is null;

  select coalesce(sum(pay.amount), 0) into paid_apart
  from public.payments pay
  where pay.voided_at is null and pay.purpose <> 'bill'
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
returns numeric
language plpgsql
stable
security definer
set search_path = ''
as $$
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
    and received_at >= stay.admitted_at
    and (stay.discharged_at is null or received_at <= stay.discharged_at);

  select coalesce(sum(pay.amount), 0) into bills_paid
  from public.bills b join public.payments pay on pay.id = b.payment_id
  where b.admission_id = stay.id and b.status = 'paid' and pay.voided_at is null;

  select coalesce(sum(pay.amount), 0) into paid_apart
  from public.payments pay
  where pay.voided_at is null and pay.purpose <> 'bill'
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
returns table (patient_id bigint, kind text, item_id bigint, at timestamptz, words text, amount numeric)
language sql
stable
security definer
set search_path = ''
as $$
  select b.patient_id, 'bill'::text, b.id, b.created_at,
         coalesce(b.note, 'Bill') as words,
         coalesce(private.bill_total(b.id), 0) as amount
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

create or replace function private.debt_detail(patient bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  summary record;
  items jsonb;
  paid jsonb;
  who record;
begin
  if not ((select private.can_take_payment()) or (select private.sets_prices())) then
    raise exception 'Only the Front Desk, a doctor, the matron or the admin sees the debts' using errcode = '42501';
  end if;
  select full_name, patient_number, phone into who from public.patients where id = patient;
  if not found then
    return null;
  end if;
  insert into public.activity_log (actor_id, action, table_name, record_id, patient_id)
  values ((select auth.uid()), 'read', 'debt', patient::text, patient);
  insert into public.debt_touches (patient_id, touched_at) values (patient, now())
  on conflict (patient_id) do update set touched_at = now();

  select * into summary from private.debt_summary() s where s.patient_id = patient;
  if not found then
    return jsonb_build_object('patient_id', patient, 'full_name', who.full_name,
                              'patient_number', who.patient_number, 'phone', who.phone, 'owed', 0,
                              'items', '[]'::jsonb, 'payments', '[]'::jsonb, 'state', 'none');
  end if;
  select coalesce(jsonb_agg(entry.item order by entry.at), '[]'::jsonb)
  into items
  from (
    select i.at, jsonb_build_object('kind', i.kind, 'id', i.item_id, 'at', i.at,
                                    'words', i.words, 'amount', i.amount) as item
    from private.debt_items() i where i.patient_id = patient
    union all
    -- The bills of a stay that owes: what was billed (the balance is the stay's
    -- bills less its deposits and payments).
    select b.created_at, jsonb_build_object('kind', 'bill', 'id', b.id, 'at', b.created_at,
                                            'words', coalesce(b.note, 'Bill'),
                                            'amount', coalesce(private.bill_total(b.id), 0),
                                            'status', b.status)
    from public.bills b
    where b.admission_id in (select s.admission_id from private.debt_stays() s where s.patient_id = patient)
      and b.status <> 'voided'
  ) entry;
  select coalesce(jsonb_agg(jsonb_build_object('at', pay.received_at, 'amount', pay.amount,
                                               'purpose', pay.purpose, 'mode', pay.mode) order by pay.received_at desc), '[]'::jsonb)
  into paid
  from (select * from public.payments p2 where p2.patient_id = patient and p2.voided_at is null
        order by p2.received_at desc limit 50) pay;
  return jsonb_build_object(
    'patient_id', patient, 'full_name', who.full_name, 'patient_number', who.patient_number,
    'phone', who.phone, 'owed', summary.owed, 'since', summary.since, 'state', summary.state,
    'items', items, 'payments', paid);
end;
$$;
