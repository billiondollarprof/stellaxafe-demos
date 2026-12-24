-- =============================================================================
-- 20261223231500_bill_checks_after_review.sql
--
-- What this is: the faults the second agent found in request 365 before it
-- went live (2026-12-23), closed.
--   1. A deposit paid while the patient was in also pays for the drugs and
--      tests on the bill, when a discount or a change closes the bill later.
--      Before, the Front Desk could be asked to take that money again.
--   2. After the patient goes home, the bills of the stay cannot go below the
--      deposits paid on them, by a change, a discount or a cancelled bill.
--   3. A bill cancelled after the patient went home closes the others when
--      they are already covered. Before, one stayed waiting with 0 to pay.
--   4. Medicines given cannot be taken off a bill while a later bill counts the
--      doses after it, or those doses would be on no bill.
--   5. A change is refused when somebody else changed the bill, or its
--      discount, after the form was opened.
--   6. A payment, a deposit or a change waits for a discharge, and the other
--      way round.
--   7. The admin's download of everything includes what bills said before.
--
-- Never: ask a patient twice for the same money.
-- =============================================================================


-- ===== 1. Would this bill, at this new amount, go below the deposits? =====
-- For a stay, its deposits are on any of its bills, so all are compared.
create function private.below_deposits(the_bill bigint, new_amount numeric)
returns boolean language sql stable security definer set search_path = ''
as $$
  select case
    when b.admission_id is null then new_amount < b.deposited
    else (select sum(o.deposited) > sum(case when o.id = b.id then new_amount
                                             else private.bill_total(o.id) end)
          from public.bills o
          where o.admission_id = b.admission_id and o.status <> 'voided')
  end
  from public.bills b where b.id = the_bill;
$$;
revoke execute on function private.below_deposits(bigint, numeric) from public, anon, authenticated;


-- ===== 2. Holding a bill also waits for a discharge =====
create or replace function private.lock_bill(the_bill bigint)
returns public.bills language plpgsql security definer set search_path = ''
as $$
declare
  wanted public.bills;
begin
  -- The same lock admitting and discharging take, so none of them works out
  -- the stay's balance while another changes it.
  perform pg_advisory_xact_lock(hashtext('admit:' || patient_id::text)) from public.bills where id = the_bill;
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


-- ===== 3. A stay's own deposit pays for its drugs and tests too =====
create or replace function private.close_if_covered(the_bill bigint)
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
         or pay.id in (select b.payment_id from public.bills b where b.admission_id = wanted.admission_id)
         -- A deposit from while the patient was in.
         or (pay.for_bill is null and pay.purpose = 'deposit' and exists (
               select 1 from public.admissions a
               where a.id = wanted.admission_id and a.patient_id = pay.patient_id
                 and pay.received_at between a.admitted_at and a.discharged_at)))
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


-- ===== 4. A discount, a change and a cancelled bill keep to the deposits =====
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
  if private.below_deposits(bill, gross - given) then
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

create or replace function private.edit_bill(bill bigint, lines jsonb, bill_note text, discount numeric)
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
  if private.below_deposits(bill, total - given) then
    return 'below_deposit';
  end if;
  -- A later bill counted the doses after this one's. Taken off here, this
  -- bill's doses would be on no bill at all, so the later one goes first.
  if exists (select 1 from public.bill_lines l where l.bill_id = bill and l.kind = 'medicines_given')
     and not exists (select 1 from jsonb_array_elements(lines) line where line ->> 'kind' = 'medicines_given')
     and exists (select 1 from public.bills b
                 where b.admission_id = wanted.admission_id and b.status <> 'voided'
                   and b.id <> bill and b.medicines_until > wanted.medicines_until) then
    return 'later_bill';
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
  wanted := private.lock_bill(bill);
  if wanted.created_by <> me or not (select private.is_active_staff()) then
    raise exception 'Only the person who made a bill can void it' using errcode = '42501';
  end if;
  if wanted.status = 'paid' then
    return 'already_paid';
  end if;
  -- Money is already taken against it: it cannot vanish with the bill.
  if wanted.status = 'awaiting_payment'
     and (wanted.deposited > 0 or private.below_deposits(bill, 0)) then
    return 'has_deposit';
  end if;
  if wanted.status = 'awaiting_payment' then
    update public.bills set status = 'voided', voided_by = me, voided_at = now() where id = bill;
    -- Gone home, and what is left of the stay is already paid: it closes.
    if wanted.admission_id is not null then
      perform private.close_if_covered(bill);
    end if;
  end if;
  return 'voided';
end;
$$;


-- ===== 5. A change made from what the person saw =====
-- discount_seen and changes_seen are what the form was opened with. If either
-- is different now, nothing is saved.
create function private.edit_bill_if_same(bill bigint, lines jsonb, bill_note text, discount numeric,
                                          discount_seen numeric, changes_seen integer)
returns text language plpgsql security definer set search_path = ''
as $$
declare
  wanted public.bills;
begin
  wanted := private.lock_bill(bill);
  if not (select private.may_change_bill(wanted.created_by)) then
    raise exception 'Only an admin, or the person who made the bill, changes it' using errcode = '42501';
  end if;
  if wanted.status = 'awaiting_payment'
     and (wanted.discount is distinct from round(discount_seen, 2)
          or (select count(*) from public.bill_edits e where e.bill_id = bill) is distinct from changes_seen) then
    return 'changed';
  end if;
  return private.edit_bill(bill, lines, bill_note, discount);
end;
$$;
create function public.edit_bill_if_same(bill bigint, lines jsonb, bill_note text, discount numeric,
                                         discount_seen numeric, changes_seen integer)
returns text language sql set search_path = ''
as $$ select private.edit_bill_if_same(bill, lines, bill_note, discount, discount_seen, changes_seen); $$;
revoke execute on function public.edit_bill_if_same(bigint, jsonb, text, numeric, numeric, integer) from public, anon;
grant  execute on function public.edit_bill_if_same(bigint, jsonb, text, numeric, numeric, integer) to authenticated;
revoke execute on function private.edit_bill_if_same(bigint, jsonb, text, numeric, numeric, integer) from public, anon;
grant  execute on function private.edit_bill_if_same(bigint, jsonb, text, numeric, numeric, integer) to authenticated;


-- ===== 6. The admin's download includes what bills said before =====
CREATE OR REPLACE FUNCTION private.export_everything(pin text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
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
    'patient_phones',
    -- Added 2026-12-23 (request 365).
    'bill_edits'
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
