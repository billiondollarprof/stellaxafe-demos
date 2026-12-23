-- =============================================================================
-- 20261223073028_money_seen_and_payment_checked.sql
--
-- What this is:
--   1. private.sees_money(): who may SEE money (payment takers, and anybody
--      with admin access). Seeing is now apart from taking.
--   2. The History totals, a stay's bill, the debts list and one debt ask
--      that question. Only the question changes in each.
--   3. pay_bill_if_same(): records a bill's payment only when the amount to
--      pay is still the one on the screen.
--   4. add_patient_phone(): a patient who stopped messages stays stopped on a
--      number that had once stopped and started again.
--   No table changes, no data changes, nothing is dropped.
--
-- Why: Anthony, 2026-12-23 (request 363), asked if a doctor or nurse with
-- admin access should see the money totals: "Yes, they should see the total."
-- And "prepare the small database" fix for messages, and check the bills and
-- discounts again. Since 353, a nurse, pharmacist or lab person with admin
-- access could not discharge, because discharging reads the stay's bill.
--
-- Rules:
--   - Taking payment stays with the Front Desk and Admin roles (353).
--   - The amounts may still be changed by the Front Desk for one patient. The
--     check compares what the screen was opened with, not what is typed.
--
-- Never: use sees_money() to let anybody record or change a payment.
-- =============================================================================

-- ===== 1. Who may see money =====
create function private.sees_money()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select (select private.can_take_payment()) or (select private.is_admin());
$$;
revoke execute on function private.sees_money() from public, anon;
grant  execute on function private.sees_money() to authenticated;

-- ===== 2. The four places that show money ask it =====
-- Each is its latest version with one line changed: the question.

-- From 20261116155137_history_summaries.sql
create or replace function private.money_summary(p_from timestamptz, p_to timestamptz, p_mine boolean, p_staff uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  answer jsonb;
  -- Whose payments: the Front Desk only ever their own; an admin everybody,
  -- or one person (p_staff), or their own (p_mine).
  only_staff uuid;
begin
  if not (select private.sees_money()) then
    raise exception 'Only the Front Desk and admins see money' using errcode = '42501';
  end if;
  perform private.check_period(p_from, p_to);
  if not (select private.is_admin()) then
    only_staff := me;
  elsif p_mine then
    only_staff := me;
  else
    only_staff := p_staff;
  end if;

  with paid as (
    select p.id, p.amount, p.mode::text as mode, p.received_at, p.receipt_number,
           pt.patient_number, s.full_name as taken_by,
           case when p.purpose = 'registration_card' then 'card_' || pt.category::text
                else p.purpose::text end as category
    from public.payments p
    join public.patients pt on pt.id = p.patient_id
    left join public.staff s on s.id = p.received_by
    where p.received_at >= p_from and p.received_at < p_to
      and p.voided_at is null
      and (only_staff is null or p.received_by = only_staff)
  )
  select jsonb_build_object(
    'total', coalesce((select sum(amount) from paid), 0),
    'count', (select count(*) from paid),
    'by_category', coalesce((
      select jsonb_agg(jsonb_build_object('key', category, 'count', n, 'amount', total) order by total desc)
      from (select category, count(*) as n, sum(amount) as total from paid group by category) c
    ), '[]'::jsonb),
    'by_mode', coalesce((
      select jsonb_agg(jsonb_build_object('key', mode, 'count', n, 'amount', total) order by mode)
      from (select mode, count(*) as n, sum(amount) as total from paid group by mode) m
    ), '[]'::jsonb),
    'payments', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', id, 'at', received_at, 'receipt', receipt_number, 'patient', patient_number,
        'category', category, 'mode', mode, 'amount', amount, 'taken_by', taken_by
      ) order by received_at desc)
      from (select * from paid order by received_at desc limit 500) latest
    ), '[]'::jsonb),
    'registered', coalesce((
      select jsonb_agg(jsonb_build_object(
        'at', created_at, 'patient', patient_number, 'category', category::text,
        'old_file', from_old_file
      ) order by created_at desc)
      from (
        select created_at, patient_number, category, from_old_file from public.patients
        where created_at >= p_from and created_at < p_to and voided_at is null
          and (only_staff is null or created_by = only_staff)
        order by created_at desc limit 500
      ) r
    ), '[]'::jsonb)
  ) into answer;
  return answer;
end;
$$;
revoke execute on function private.money_summary(timestamptz, timestamptz, boolean, uuid) from public, anon;
grant  execute on function private.money_summary(timestamptz, timestamptz, boolean, uuid) to authenticated;

-- From 20261221191949_bill_discount.sql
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
revoke execute on function private.bill_statement(bigint) from public, anon;
grant  execute on function private.bill_statement(bigint) to authenticated;

-- From 20261202101207_outstanding_balances.sql
create or replace function private.outstanding_debts(search text, old boolean)
returns table (patient_id bigint, full_name text, patient_number text, owed numeric, since timestamptz,
               state text, last_touched timestamptz)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not ((select private.sees_money()) or (select private.sets_prices())) then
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

-- From 20261221191949_bill_discount.sql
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
  if not ((select private.sees_money()) or (select private.sets_prices())) then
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
revoke execute on function private.debt_detail(bigint) from public, anon;
grant  execute on function private.debt_detail(bigint) to authenticated;

-- ===== 3. Pay a bill only if the amount is still the same =====
-- 'changed': an admin gave a discount, or a deposit was taken, after the
-- screen was opened. Nothing is recorded; the screen shows the new amount.
create function private.pay_bill_if_same(
  bill bigint, lines jsonb, paid_by public.payment_mode, amount_due numeric)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  wanted public.bills;
  due numeric(12, 2);
begin
  if not (select private.can_take_payment()) then
    raise exception 'Only the Front Desk can record payments' using errcode = '42501';
  end if;
  -- A stay's bills are locked together, in one order, so a discount on any of
  -- them waits until this payment is saved.
  perform 1 from public.bills b
  where b.id = bill
     or (b.admission_id is not null
         and b.admission_id = (select admission_id from public.bills where id = bill))
  order by b.id for update;
  select * into wanted from public.bills where id = bill;
  if not found then
    raise exception 'No such bill' using errcode = '22023';
  end if;
  if wanted.status = 'awaiting_payment' then
    if exists (select 1 from public.admissions a
               where a.id = wanted.admission_id and a.discharged_at is null) then
      -- A stay pays its balance.
      due := (private.bill_statement(wanted.patient_id) ->> 'balance')::numeric;
    else
      due := private.bill_total(bill);
    end if;
    if amount_due is null or due <> round(amount_due, 2) then
      return 'changed';
    end if;
  end if;
  return private.pay_bill(bill, lines, paid_by);
end;
$$;
revoke execute on function private.pay_bill_if_same(bigint, jsonb, public.payment_mode, numeric) from public, anon;
grant  execute on function private.pay_bill_if_same(bigint, jsonb, public.payment_mode, numeric) to authenticated;

create function public.pay_bill_if_same(
  bill bigint, lines jsonb, paid_by public.payment_mode, amount_due numeric)
returns text language sql set search_path = ''
as $$ select private.pay_bill_if_same(bill, lines, paid_by, amount_due); $$;
revoke execute on function public.pay_bill_if_same(bigint, jsonb, public.payment_mode, numeric) from public, anon;
grant  execute on function public.pay_bill_if_same(bigint, jsonb, public.payment_mode, numeric) to authenticated;

-- ===== 4. Stopped messages stay stopped =====
-- From 20261222112841_patient_details_lock.sql
create or replace function private.add_patient_phone(patient bigint, new_phone text, make_main boolean)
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
  on conflict (phone) do update
    set stopped = true, how = excluded.how, changed_by = excluded.changed_by, changed_at = excluded.changed_at
    where not message_stops.stopped;

  update public.patients set phone = clean where id = patient;
  return 'main';
end;
$$;
revoke execute on function private.add_patient_phone(bigint, text, boolean) from public, anon;
grant  execute on function private.add_patient_phone(bigint, text, boolean) to authenticated;
