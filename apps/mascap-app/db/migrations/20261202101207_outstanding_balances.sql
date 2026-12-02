-- =============================================================================
-- 20261202101207_outstanding_balances.sql
--
-- What this is: the outstanding balances section. A list of everybody the system
-- shows as owing, one open debt with everything behind it, "Write off the debt"
-- (with the PIN), and the old debts after 6 months. Two small tables, and
-- functions that read the money tables already there. Nothing is deleted.
--
-- Why: Anthony, 2026-12-02 (requests 273 and 276): "build the outstanding balance
-- section that lists all the people with an outstanding balance... every single
-- person, whether admitted or not admitted, but the system is showing they are
-- owing... when they click on the person's name, the system shows the name, the
-- information of the person, what the person bought, what the person is owing,
-- when... a button to cancel their debt" ("Write off the debt"). "When the
-- person pays, their name automatically leaves that section." Old debts after
-- 6 months of nobody touching them: "hidden from the main list. Still
-- searchable."
--
-- Rules:
--   - Who sees the list and a debt: the Front Desk, a doctor (the consulting
--     room), the matron, the admin (the same people who see a bill).
--   - Who writes a debt off: a doctor, the matron or the admin, with their own
--     PIN, and a reason. Never the Front Desk. Not while the patient is still
--     admitted. It is recorded (who, when, why, what), never deleted.
--   - A debt is what is still unpaid: a stay with a balance (its bills less its
--     deposits and payments), still admitted or discharged on credit; and an
--     outpatient's bill, prescription or lab test awaiting payment for more than
--     a day (a normal pay first request is not a debt until a day has passed). Paid in any way, it leaves the list by itself:
--     the list is worked out from the money tables, never kept apart.
--   - A debt is "old" when nothing has touched it for 6 months: no new item, no
--     payment, no visit, nobody opening it. Opening an old debt touches it.
--
-- Never: delete or change a payment, bill, prescription or lab request; show
-- the list to anybody who may not see bills; write off without the PIN.
-- =============================================================================


-- ===== 1. The two small tables =====

-- A write-off: who, when, why, how much, and exactly which items it covered.
create table public.debt_writeoffs (
  id               bigint generated always as identity primary key,
  patient_id       bigint not null references public.patients (id),
  amount           numeric(12, 2) not null check (amount > 0),
  reason           text not null check (length(trim(reason)) between 3 and 160),
  bills            bigint[] not null default '{}',
  prescriptions    bigint[] not null default '{}',
  labs             bigint[] not null default '{}',
  admissions       bigint[] not null default '{}',
  written_off_by   uuid not null references public.staff (id),
  written_off_at   timestamptz not null default now()
);
create index debt_writeoffs_patient_idx on public.debt_writeoffs (patient_id, written_off_at desc);

-- The last time somebody opened a patient's debt (keeps it out of "old").
create table public.debt_touches (
  patient_id  bigint primary key references public.patients (id),
  touched_at  timestamptz not null default now()
);

-- Supabase gives every new table full rights. Take them all away first.
-- Writes happen only through the functions below.
revoke all on public.debt_writeoffs, public.debt_touches from anon, authenticated;
alter table public.debt_writeoffs enable row level security;
alter table public.debt_touches   enable row level security;

grant select on public.debt_writeoffs to authenticated;

create policy debt_writeoffs_read on public.debt_writeoffs
  for select to authenticated
  using ((select private.can_take_payment()) or (select private.sets_prices()));
-- debt_touches: no policy, no grant. Only the functions read or write it.


-- ===== 2. The balance of one stay, open or discharged =====
-- The same sums as private.bill_statement, for one stay, without the permission
-- check and without the activity log line (the list asks for many stays). A
-- test keeps the two equal.
create function private.admission_balance(stay_id bigint)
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
  select coalesce(sum((select sum(l.amount) from public.bill_lines l where l.bill_id = b.id)), 0)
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

revoke execute on function private.admission_balance(bigint) from public, anon;
grant  execute on function private.admission_balance(bigint) to authenticated;


-- ===== 3. The stays that owe =====
-- A stay still open with a balance above 0, or a discharged stay (on credit)
-- with a bill still awaiting payment and a balance above 0. Written off stays
-- are left out.
create function private.debt_stays()
returns table (patient_id bigint, admission_id bigint, owed numeric, since timestamptz, state text)
language sql
stable
security definer
set search_path = ''
as $$
  select a.patient_id, a.id, private.admission_balance(a.id),
         coalesce(a.discharged_at, a.admitted_at),
         case when a.discharged_at is null then 'admitted' else 'discharged' end
  from public.admissions a
  where (a.discharged_at is null
         or exists (select 1 from public.bills b where b.admission_id = a.id and b.status = 'awaiting_payment'))
    and private.admission_balance(a.id) > 0
    and not exists (select 1 from public.debt_writeoffs w where a.id = any (w.admissions));
$$;

revoke execute on function private.debt_stays() from public, anon;
grant  execute on function private.debt_stays() to authenticated;


-- ===== 3b. Every unpaid item of an outpatient, after a day =====
-- A bill with no stay, a prescription or a lab test awaiting payment for more
-- than a day (a normal pay first request is not a debt until a day has passed),
-- not already on a bill. Of patients not admitted now. Written off items are
-- left out.
create function private.debt_items()
returns table (patient_id bigint, kind text, item_id bigint, at timestamptz, words text, amount numeric)
language sql
stable
security definer
set search_path = ''
as $$
  select b.patient_id, 'bill'::text, b.id, b.created_at,
         coalesce(b.note, 'Bill') as words,
         coalesce((select sum(l.amount) from public.bill_lines l where l.bill_id = b.id), 0) as amount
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

revoke execute on function private.debt_items() from public, anon;
grant  execute on function private.debt_items() to authenticated;


-- ===== 4. One row per patient who owes =====
create function private.debt_summary()
returns table (patient_id bigint, owed numeric, since timestamptz, state text, last_touched timestamptz)
language sql
stable
security definer
set search_path = ''
as $$
  with parts as (
    select s.patient_id, s.owed, s.since, s.state from private.debt_stays() s
    union all
    select i.patient_id, i.amount, i.at, 'outpatient'::text from private.debt_items() i
  ), per as (
    select x.patient_id, sum(x.owed) as owed, min(x.since) as since,
           case when bool_or(x.state = 'admitted') then 'admitted'
                when bool_or(x.state = 'discharged') then 'discharged'
                else 'outpatient' end as state
    from parts x
    group by x.patient_id
    having sum(x.owed) > 0
  )
  select j.patient_id, j.owed, j.since, j.state,
         greatest(
           j.since,
           coalesce((select max(pay.received_at) from public.payments pay where pay.patient_id = j.patient_id), j.since),
           coalesce((select max(q.created_at) from public.queue_entries q where q.patient_id = j.patient_id), j.since),
           coalesce((select t.touched_at from public.debt_touches t where t.patient_id = j.patient_id), j.since)
         ) as last_touched
  from per j;
$$;

revoke execute on function private.debt_summary() from public, anon;
grant  execute on function private.debt_summary() to authenticated;


-- ===== 5. The list: the main one, or the old debts; with a search =====
create function private.outstanding_debts(search text, old boolean)
returns table (patient_id bigint, full_name text, patient_number text, owed numeric, since timestamptz,
               state text, last_touched timestamptz)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not ((select private.can_take_payment()) or (select private.sets_prices())) then
    raise exception 'Only the Front Desk, a doctor, the matron or the admin sees the debts' using errcode = '42501';
  end if;
  return query
  select s.patient_id, p.full_name, p.patient_number, s.owed, s.since, s.state, s.last_touched
  from private.debt_summary() s
  join public.patients p on p.id = s.patient_id
  where (s.last_touched < now() - interval '6 months') = coalesce(old, false)
    and (search is null or length(trim(search)) = 0
         or p.full_name ilike '%' || trim(search) || '%'
         or p.patient_number ilike '%' || trim(search) || '%')
  order by s.since;
end;
$$;

revoke execute on function private.outstanding_debts(text, boolean) from public, anon;
grant  execute on function private.outstanding_debts(text, boolean) to authenticated;

create function public.outstanding_debts(search text default null, old boolean default false)
returns table (patient_id bigint, full_name text, patient_number text, owed numeric, since timestamptz,
               state text, last_touched timestamptz)
language sql
security invoker
set search_path = ''
as $$
  select * from private.outstanding_debts(search, old);
$$;

revoke execute on function public.outstanding_debts(text, boolean) from public, anon;
grant  execute on function public.outstanding_debts(text, boolean) to authenticated;


-- ===== 6. One debt, with everything behind it =====
-- Opening it counts as touching it, and is written down like every look.
create function private.debt_detail(patient bigint)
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
                                            'amount', coalesce((select sum(l.amount) from public.bill_lines l where l.bill_id = b.id), 0),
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

revoke execute on function private.debt_detail(bigint) from public, anon;
grant  execute on function private.debt_detail(bigint) to authenticated;

create function public.debt_detail(patient bigint)
returns jsonb
language sql
security invoker
set search_path = ''
as $$
  select private.debt_detail(patient);
$$;

revoke execute on function public.debt_detail(bigint) from public, anon;
grant  execute on function public.debt_detail(bigint) to authenticated;


-- ===== 7. Write off the debt (with the PIN) =====
-- Answers: written_off, nothing_owed, still_admitted, no_pin, locked, wrong_pin.
create function private.write_off_debt(patient bigint, reason text, pin text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  total_owed numeric(12, 2);
  bill_ids bigint[];
  prescription_ids bigint[];
  lab_ids bigint[];
  stay_ids bigint[];
  checked text;
  made bigint;
begin
  if not (select private.can_discharge_on_credit()) then
    raise exception 'Only a doctor, the matron or the admin writes off a debt' using errcode = '42501';
  end if;
  if reason is null or length(trim(reason)) not between 3 and 160 then
    raise exception 'Give the reason, 3 to 160 letters' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtext('writeoff:' || patient::text));
  if exists (select 1 from public.admissions where patient_id = patient and discharged_at is null) then
    return 'still_admitted';
  end if;
  select coalesce(sum(i.amount), 0),
         coalesce(array_agg(i.item_id) filter (where i.kind = 'bill'), '{}'),
         coalesce(array_agg(i.item_id) filter (where i.kind = 'prescription'), '{}'),
         coalesce(array_agg(i.item_id) filter (where i.kind = 'lab'), '{}')
  into total_owed, bill_ids, prescription_ids, lab_ids
  from private.debt_items() i where i.patient_id = patient;
  select total_owed + coalesce(sum(s.owed), 0), coalesce(array_agg(s.admission_id), '{}')
  into total_owed, stay_ids
  from private.debt_stays() s where s.patient_id = patient;
  if total_owed <= 0 then
    return 'nothing_owed';
  end if;
  -- The last step: this person's own PIN.
  checked := private.check_my_pin(pin);
  if checked = 'no_pin' then return 'no_pin'; end if;
  if checked = 'locked' then return 'locked'; end if;
  if checked <> 'ok' then return 'wrong_pin'; end if;

  insert into public.debt_writeoffs (patient_id, amount, reason, bills, prescriptions, labs, admissions, written_off_by)
  values (patient, total_owed, trim(reason), bill_ids, prescription_ids, lab_ids, stay_ids, (select auth.uid()))
  returning id into made;
  insert into public.activity_log (actor_id, action, table_name, record_id, patient_id)
  values ((select auth.uid()), 'insert', 'debt_writeoffs', made::text, patient);
  return 'written_off';
end;
$$;

revoke execute on function private.write_off_debt(bigint, text, text) from public, anon;
grant  execute on function private.write_off_debt(bigint, text, text) to authenticated;

create function public.write_off_debt(patient bigint, reason text, pin text)
returns text
language sql
security invoker
set search_path = ''
as $$
  select private.write_off_debt(patient, reason, pin);
$$;

revoke execute on function public.write_off_debt(bigint, text, text) from public, anon;
grant  execute on function public.write_off_debt(bigint, text, text) to authenticated;
