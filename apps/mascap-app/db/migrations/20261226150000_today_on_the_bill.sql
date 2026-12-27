-- =============================================================================
-- 20261226150000_today_on_the_bill.sql: what a patient who is not admitted had
-- and paid today, for the bill screen, and the right amount left when a bill
-- of a stay is cancelled (request 370, 2026-12-26).
--
-- Why: Anthony: "beneath every item that was paid for... a little green... that
-- says paid... the total amount and balance to pay. That way the doctor can't
-- make mistake on the total bill." And: "not even the last 24 hours, but the
-- particular day using the proper time zone... today is today."
--
-- It only reads. No table, bill or payment changes.
-- Never: count an earlier visit, or the last 24 hours. Today starts at
-- midnight in Nigeria, wherever the database runs.
-- =============================================================================

-- ===== 1. Today, for a patient who is not admitted =====
-- Each thing once: an order, a bill, or a payment taken by itself (a card, a
-- consultation). left is what is still to pay on it; amount is null when an
-- order has something with no price, named in unpriced.
create function private.bill_today(patient bigint)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  -- Midnight in Nigeria at the start of today.
  since timestamptz := date_trunc('day', now() at time zone 'Africa/Lagos') at time zone 'Africa/Lagos';
  found_items jsonb;
begin
  if not ((select private.sets_prices()) or (select private.sees_money())) then
    raise exception 'Only the doctor, the matron, the Front Desk or the admin sees the bill' using errcode = '42501';
  end if;
  -- A look at what the patient took is written down, as every look is.
  insert into public.activity_log (actor_id, action, table_name, record_id, patient_id)
  values ((select auth.uid()), 'read', 'bill_today', patient::text, patient);

  with orders as (
    -- Prescriptions made today, not on a bill.
    select 'drugs' as kind, p.id, p.prescribed_at as at, p.payment_id,
           (select string_agg(concat_ws(' ', i.drug, i.strength), ', ' order by i.id)
            from public.prescription_items i where i.prescription_id = p.id) as words,
           (select sum(i.price) from public.prescription_items i where i.prescription_id = p.id) as priced,
           (select coalesce(jsonb_agg(concat_ws(' ', i.drug, i.strength) order by i.id), '[]'::jsonb)
            from public.prescription_items i where i.prescription_id = p.id and i.price is null) as unpriced
    from public.prescriptions p
    where p.patient_id = patient and p.status <> 'voided' and p.prescribed_at >= since
      and not exists (select 1 from public.bills b
                      where b.patient_id = patient and b.status <> 'voided'
                        and p.id = any (b.covers_prescriptions))
    union all
    -- Lab requests made today, not on a bill.
    select 'lab', r.id, r.requested_at, r.payment_id, array_to_string(r.tests, ', '),
           (select sum((r.prices ->> test)::numeric) from unnest(r.tests) test),
           (select coalesce(jsonb_agg(test), '[]'::jsonb) from unnest(r.tests) test
            where r.prices ->> test is null)
    from public.lab_requests r
    where r.patient_id = patient and r.status <> 'voided' and r.requested_at >= since
      and not exists (select 1 from public.bills b
                      where b.patient_id = patient and b.status <> 'voided'
                        and r.id = any (b.covers_labs))
  ), things as (
    select o.kind, o.id, o.at, o.words,
           case when pay.id is not null then pay.amount
                when o.unpriced = '[]'::jsonb then o.priced end as amount,
           case when pay.id is not null then 0
                when o.unpriced = '[]'::jsonb then o.priced end as left_to_pay,
           case when pay.id is not null then '[]'::jsonb else o.unpriced end as unpriced
    from orders o
    left join public.payments pay on pay.id = o.payment_id and pay.voided_at is null
    union all
    -- Bills made today, after their discount. Not a bill of a stay.
    select 'bill', b.id, b.created_at,
           (select string_agg(l.item, ', ' order by l.id) from public.bill_lines l where l.bill_id = b.id),
           private.bill_total(b.id),
           case when b.status = 'paid' then 0 else private.bill_left(b.id) end,
           '[]'::jsonb
    from public.bills b
    where b.patient_id = patient and b.status <> 'voided' and b.admission_id is null
      and b.created_at >= since
    union all
    -- Paid today by itself, for no order and no bill.
    select 'payment', pay.id, pay.received_at,
           coalesce((select string_agg(l.label, ', ' order by l.id)
                     from public.payment_lines l where l.payment_id = pay.id), pay.description, pay.purpose::text),
           pay.amount, 0, '[]'::jsonb
    from public.payments pay
    where pay.patient_id = patient and pay.voided_at is null and pay.received_at >= since
      and pay.purpose not in ('bill', 'deposit')
      and not exists (select 1 from public.prescriptions p where p.payment_id = pay.id)
      and not exists (select 1 from public.lab_requests r where r.payment_id = pay.id)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'kind', kind, 'id', id, 'at', at, 'words', words, 'amount', amount,
           'left', left_to_pay, 'unpriced', unpriced) order by at, kind, id), '[]'::jsonb)
  into found_items from things;
  return found_items;
end;
$$;

-- What the screen calls.
create function public.bill_today(patient bigint)
returns jsonb language sql set search_path = ''
as $$ select private.bill_today(patient); $$;

revoke all on function private.bill_today(bigint), public.bill_today(bigint) from public, anon;
grant execute on function private.bill_today(bigint), public.bill_today(bigint) to authenticated;

-- ===== 2. What is left when a bill of a stay is cancelled =====
create or replace function private.left_if_cancelled(bill bigint)
returns numeric language plpgsql stable security definer set search_path = ''
as $$
declare
  wanted public.bills;
  paid_apart numeric(12, 2);
begin
  select * into wanted from public.bills where id = bill;
  -- Its maker, who may cancel it, and the people who take payment.
  if not (select private.is_active_staff())
     or not (wanted.created_by is not distinct from (select auth.uid())
             or (select private.can_take_payment())) then
    raise exception 'Only the person who made a bill can cancel it' using errcode = '42501';
  end if;
  if wanted.admission_id is not null then
    -- An order on this bill that was paid by itself leaves the stay's sums
    -- together with the bill, so its payment is not taken off the others.
    select coalesce(sum(pay.amount), 0) into paid_apart
    from public.payments pay
    where pay.voided_at is null and pay.purpose not in ('bill', 'deposit')
      and (pay.id in (select p.payment_id from public.prescriptions p
                      where p.id = any (wanted.covers_prescriptions))
        or pay.id in (select r.payment_id from public.lab_requests r
                      where r.id = any (wanted.covers_labs)));
    return greatest(private.admission_balance(wanted.admission_id)
                    - private.bill_total(bill) + paid_apart, 0);
  end if;
  return coalesce((
    select sum(private.bill_left(o.id)) from public.bills o
    where o.patient_id = wanted.patient_id and o.id <> bill
      and o.admission_id is null and o.status = 'awaiting_payment'), 0);
end;
$$;
