-- =============================================================================
-- 20261224190000_orders_without_a_price.sql
--
-- What this is: a prescription or a lab request goes with or without a price,
-- and the Front Desk puts the price the doctor left out (request 368).
--
-- Why: Anthony, 2026-12-24: "they can still request for lab without putting
-- the price, and they can still do prescription without putting the price...
-- a lab request or drug prescription that comes to the front desk without an
-- amount is what the front desk can now put price on". 20261223234500 had
-- refused them. Only a BILL needs its amount.
--
-- Also: the last amount used for a drug or a test, to suggest when there is no
-- standard price; and what is left to pay when a bill is cancelled ("the system
-- should just show the amounts they are canceling and how much is left").
--
-- Never: let the Front Desk change an amount the doctor set.
-- =============================================================================


-- ===== 1. Sending: a price is optional, and right when given =====
CREATE OR REPLACE FUNCTION private.prescribe(patient bigint, items jsonb, prescription_note text, send_to text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  new_id bigint;
  drugs text;
begin
  if not (select private.is_doctor()) then
    raise exception 'Only a doctor can prescribe' using errcode = '42501';
  end if;
  if send_to not in ('front_desk', 'pharmacy') then
    raise exception 'Send it to the Front Desk or the Pharmacy' using errcode = '22023';
  end if;
  if not exists (select 1 from public.patients where id = patient and voided_at is null) then
    raise exception 'No such patient' using errcode = '22023';
  end if;
  if jsonb_typeof(items) <> 'array' or jsonb_array_length(items) not between 1 and 20 then
    raise exception 'Add between 1 and 20 drugs' using errcode = '22023';
  end if;
  -- A price, when given, is above 0 and below 100,000,000 naira (request 235).
  if exists (
    select 1 from jsonb_array_elements(items) item
    where nullif(item ->> 'price', '') is not null
      and ((item ->> 'price')::numeric <= 0 or (item ->> 'price')::numeric >= 100000000)
  ) then
    raise exception 'A price is above 0' using errcode = '22023';
  end if;

  -- Two taps at the same moment wait here for each other.
  perform pg_advisory_xact_lock(hashtext('prescribe:' || (select auth.uid())::text || ':' || patient::text));
  select string_agg(lower(trim(item ->> 'drug')), '|' order by lower(trim(item ->> 'drug')))
  into drugs from jsonb_array_elements(items) item;
  if exists (
    select 1 from public.prescriptions p
    where p.prescribed_by = (select auth.uid())
      and p.patient_id = patient
      and p.prescribed_at > now() - interval '30 seconds'
      and (select string_agg(lower(i.drug), '|' order by lower(i.drug))
           from public.prescription_items i where i.prescription_id = p.id) = drugs
  ) then
    return 'already_sent';
  end if;

  insert into public.prescriptions (patient_id, note, status)
  values (patient, nullif(trim(prescription_note), ''),
          case send_to when 'front_desk' then 'awaiting_payment'::public.prescription_status
                       else 'awaiting_dispense'::public.prescription_status end)
  returning id into new_id;

  insert into public.prescription_items (prescription_id, drug, strength, dose, how_often, days, quantity, note, price)
  select new_id, trim(item ->> 'drug'),
         nullif(trim(item ->> 'strength'), ''), nullif(trim(item ->> 'dose'), ''),
         nullif(trim(item ->> 'how_often'), ''), (item ->> 'days')::integer,
         nullif(trim(item ->> 'quantity'), ''), nullif(trim(item ->> 'note'), ''),
         round(nullif(item ->> 'price', '')::numeric, 2)
  from jsonb_array_elements(items) item;

  -- This doctor's price for next time (request 235: "record that price in
  -- case of next time... so that particular consultant can use it again").
  insert into public.my_prices (staff_id, kind, item, amount)
  select (select auth.uid()), 'drug',
         lower(trim(concat_ws(' ', trim(item ->> 'drug'), nullif(trim(item ->> 'strength'), '')))),
         round((item ->> 'price')::numeric, 2)
  from jsonb_array_elements(items) item
  where nullif(item ->> 'price', '') is not null
  on conflict (staff_id, kind, item) do update set amount = excluded.amount, updated_at = now();
  return 'sent';
end;
$$;

CREATE OR REPLACE FUNCTION private.request_lab(patient bigint, wanted text[], request_note text, send_to text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  clean text[];
begin
  if not (select private.has_permission('medical')) then
    raise exception 'Only doctors, nurses and the matron can request lab tests' using errcode = '42501';
  end if;
  -- front_desk: the Front Desk only; the Lab gets it once it is paid.
  -- both: the Front Desk and the Lab at once. laboratory: what an older
  -- screen sends for "Straight to the lab", now the same as both, because
  -- every request reaches the Front Desk (request 233).
  if send_to not in ('front_desk', 'both', 'laboratory') then
    raise exception 'Send it to the Front Desk, or to the Front Desk and the Lab' using errcode = '22023';
  end if;
  if not exists (select 1 from public.patients where id = patient and voided_at is null) then
    raise exception 'No such patient' using errcode = '22023';
  end if;

  -- Each test once, without spaces at the ends, in the order given.
  select array_agg(test order by first_at) into clean
  from (
    select trim(item) as test, min(position) as first_at
    from unnest(wanted) with ordinality as given(item, position)
    where length(trim(item)) between 2 and 80
    group by trim(item)
  ) tidy;
  if clean is null or cardinality(clean) = 0 or cardinality(clean) > 20 then
    raise exception 'Choose between 1 and 20 tests' using errcode = '22023';
  end if;

  -- Two taps at the same moment wait here for each other.
  perform pg_advisory_xact_lock(hashtext('lab-request:' || (select auth.uid())::text || ':' || patient::text));
  if exists (
    select 1 from public.lab_requests
    where requested_by = (select auth.uid())
      and patient_id = patient
      and tests = clean
      and requested_at > now() - interval '30 seconds'
  ) then
    return 'already_sent';
  end if;

  -- Every request waits for payment at the Front Desk; the Lab may still
  -- do the test before it is paid (request 232).
  insert into public.lab_requests (patient_id, tests, note, status, sent_to_lab)
  values (
    patient, clean, nullif(trim(request_note), ''),
    'awaiting_payment'::public.lab_status,
    send_to <> 'front_desk'
  );
  return 'sent';
end;
$$;

CREATE OR REPLACE FUNCTION private.request_lab(patient bigint, wanted text[], request_note text, send_to text, test_prices jsonb)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  clean text[];
begin
  if not (select private.has_permission('medical')) then
    raise exception 'Only doctors, nurses and the matron can request lab tests' using errcode = '42501';
  end if;
  -- front_desk: the Front Desk only; the Lab gets it once it is paid.
  -- both: the Front Desk and the Lab at once. laboratory: what an older
  -- screen sends for "Straight to the lab", now the same as both, because
  -- every request reaches the Front Desk (request 233).
  if send_to not in ('front_desk', 'both', 'laboratory') then
    raise exception 'Send it to the Front Desk, or to the Front Desk and the Lab' using errcode = '22023';
  end if;
  -- Prices: only a doctor or the matron sets them (request 235: "only doctors
  -- and matron that sets prices"); each above 0, for a test asked for.
  if test_prices is not null and test_prices <> '{}'::jsonb then
    if not (select private.sets_prices()) then
      raise exception 'Only a doctor or the matron sets prices' using errcode = '42501';
    end if;
    if jsonb_typeof(test_prices) <> 'object' or exists (
      select 1 from jsonb_each_text(test_prices) price
      where price.value::numeric <= 0 or price.value::numeric >= 100000000
         or not (trim(price.key) = any (select trim(test) from unnest(wanted) test))
    ) then
      raise exception 'A price is above 0, for a test asked for' using errcode = '22023';
    end if;
  end if;
  if not exists (select 1 from public.patients where id = patient and voided_at is null) then
    raise exception 'No such patient' using errcode = '22023';
  end if;

  -- Each test once, without spaces at the ends, in the order given.
  select array_agg(test order by first_at) into clean
  from (
    select trim(item) as test, min(position) as first_at
    from unnest(wanted) with ordinality as given(item, position)
    where length(trim(item)) between 2 and 80
    group by trim(item)
  ) tidy;
  if clean is null or cardinality(clean) = 0 or cardinality(clean) > 20 then
    raise exception 'Choose between 1 and 20 tests' using errcode = '22023';
  end if;

  -- Two taps at the same moment wait here for each other.
  perform pg_advisory_xact_lock(hashtext('lab-request:' || (select auth.uid())::text || ':' || patient::text));
  if exists (
    select 1 from public.lab_requests
    where requested_by = (select auth.uid())
      and patient_id = patient
      and tests = clean
      and requested_at > now() - interval '30 seconds'
  ) then
    return 'already_sent';
  end if;

  -- Every request waits for payment at the Front Desk; the Lab may still
  -- do the test before it is paid (request 232).
  insert into public.lab_requests (patient_id, tests, note, status, sent_to_lab, prices)
  values (
    patient, clean, nullif(trim(request_note), ''),
    'awaiting_payment'::public.lab_status,
    send_to <> 'front_desk',
    -- Keys tidied the same way as the tests (no spaces at the ends).
    (select jsonb_object_agg(trim(price.key), round(price.value::numeric, 2))
     from jsonb_each_text(coalesce(test_prices, '{}'::jsonb)) price)
  );

  -- This person's price for next time (request 235).
  insert into public.my_prices (staff_id, kind, item, amount)
  select (select auth.uid()), 'lab_test', lower(trim(price.key)), round(price.value::numeric, 2)
  from jsonb_each_text(coalesce(test_prices, '{}'::jsonb)) price
  on conflict (staff_id, kind, item) do update set amount = excluded.amount, updated_at = now();
  return 'sent';
end;
$$;


-- ===== 2. Paying: only the doctor's own prices are fixed =====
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
  -- A price the doctor set is taken as it is. One the doctor left out is the
  -- Front Desk's to put (368).
  if not (select private.is_admin()) and (
    jsonb_array_length(lines) > cardinality(wanted.tests)
    or exists (
      select 1
      from unnest(wanted.tests) with ordinality as asked(test, place)
      cross join lateral (
        select (wanted.prices ->> asked.test)::numeric as amount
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

  -- One total for several tests cannot show each doctor's price was kept.
  if not (select private.is_admin()) and exists (
    select 1 from unnest(wanted.tests) test
    where (wanted.prices ->> test) is not null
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
  -- A price the doctor set is taken as it is. One the doctor left out is the
  -- Front Desk's to put (368).
  -- The lines come in the order of the drugs.
  if not (select private.is_admin()) and (
    jsonb_array_length(lines) > (select count(*) from public.prescription_items i
                                     where i.prescription_id = prescription)
    or exists (
      select 1
      from (select i.*, row_number() over (order by i.id) as place
            from public.prescription_items i where i.prescription_id = prescription) item
      cross join lateral (
        select item.price as amount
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


-- ===== 3. The last amount used, to suggest at the Front Desk =====
-- For each name: the last one paid, else the last one a doctor or the matron
-- set. Payments that were cancelled do not count. Names match whatever the
-- capitals. Answers {name: amount}, with only the names it knows.
create index payment_lines_label on public.payment_lines (lower(trim(label)), id desc);

create function private.last_prices(what text, names text[])
returns jsonb language plpgsql stable security definer set search_path = ''
as $$
begin
  if not (select private.can_take_payment()) then
    raise exception 'Only the Front Desk can record payments' using errcode = '42501';
  end if;
  if what not in ('drug', 'lab_test') or cardinality(names) > 40 then
    raise exception 'Ask for drugs or lab tests, 40 at most' using errcode = '22023';
  end if;
  return coalesce((
    select jsonb_object_agg(found.name, found.amount)
    from (
      select asked.name, coalesce(
        (select l.amount
         from public.payment_lines l join public.payments p on p.id = l.payment_id
         where lower(trim(l.label)) = lower(trim(asked.name)) and p.voided_at is null
           and p.purpose = (case what when 'drug' then 'drugs' else 'lab_test' end)::public.payment_purpose
         order by l.id desc limit 1),
        (select m.amount from public.my_prices m
         where m.kind = what and m.item = lower(trim(asked.name))
         order by m.updated_at desc limit 1)) as amount
      from (select distinct unnest(names) as name) asked
    ) found
    where found.amount is not null
  ), '{}'::jsonb);
end;
$$;
create function public.last_prices(what text, names text[])
returns jsonb language sql stable set search_path = ''
as $$ select private.last_prices(what, names); $$;


-- ===== 4. What is left to pay when a bill is cancelled =====
-- A bill of a stay: the rest of the stay, after what was paid. Any other bill:
-- the patient's other unpaid bills. Never below 0. Changes nothing.
create function private.left_if_cancelled(bill bigint)
returns numeric language plpgsql stable security definer set search_path = ''
as $$
declare
  wanted public.bills;
begin
  select * into wanted from public.bills where id = bill;
  -- Its maker, who may cancel it, and the people who take payment.
  if not (select private.is_active_staff())
     or not (wanted.created_by is not distinct from (select auth.uid())
             or (select private.can_take_payment())) then
    raise exception 'Only the person who made a bill can cancel it' using errcode = '42501';
  end if;
  if wanted.admission_id is not null then
    return greatest(private.admission_balance(wanted.admission_id) - private.bill_total(bill), 0);
  end if;
  return coalesce((
    select sum(private.bill_left(o.id)) from public.bills o
    where o.patient_id = wanted.patient_id and o.id <> bill
      and o.admission_id is null and o.status = 'awaiting_payment'), 0);
end;
$$;
create function public.left_if_cancelled(bill bigint)
returns numeric language sql stable set search_path = ''
as $$ select private.left_if_cancelled(bill); $$;


-- ===== 5. Who may call them: signed in staff; each checks inside =====
revoke execute on function private.last_prices(text, text[]) from public, anon;
revoke execute on function public.last_prices(text, text[]) from public, anon;
revoke execute on function private.left_if_cancelled(bigint) from public, anon;
revoke execute on function public.left_if_cancelled(bigint) from public, anon;
grant execute on function private.last_prices(text, text[]) to authenticated;
grant execute on function public.last_prices(text, text[]) to authenticated;
grant execute on function private.left_if_cancelled(bigint) to authenticated;
grant execute on function public.left_if_cancelled(bigint) to authenticated;
