-- =============================================================================
-- 20261227161909_change_a_bill_with_pin.sql
--
-- What: changing a bill that was sent, or its discount, needs the person's
-- own PIN, checked here.
--
-- Why: Anthony, 2026-12-27 (request 372): "when you update a [bill], you must
-- [be] required to input your pin", because an admin may change a bill another
-- doctor prepared, "since the system keeps the log of who does what".
--
-- Rules:
--   - Who may does not change: its maker, or anybody with admin access
--     (private.may_change_bill). Nobody else. Never once it is paid.
--   - The PIN is checked first, with the same lock as the lock screen
--     (private.pin_first). It answers 'no_pin', 'locked' or 'wrong_pin' when
--     it refuses; otherwise the action answers exactly as before.
--   - The old doors without a PIN are removed, so nobody can skip it.
--   - A discount given or removed on its own now keeps what the bill said
--     before, as Update bill does, so the bill can show each amount with who
--     set it (Anthony, the same day: "it shows who prepared the [bill] and how
--     much and then the admin that updated it").
--
-- Never: change a sent bill without the signed in person's own correct PIN.
-- =============================================================================

-- ===== 1. The old doors without a PIN go =====
drop function public.edit_bill_if_same(bigint, jsonb, text, numeric, numeric, integer);
drop function public.edit_bill(bigint, jsonb, text, numeric);
drop function public.set_bill_discount(bigint, numeric);


-- ===== 2. The new doors: the PIN, then the action as before =====
create function public.edit_bill_if_same(bill bigint, lines jsonb, bill_note text, discount numeric,
                                         discount_seen numeric, changes_seen integer, pin text)
returns text language plpgsql security invoker set search_path = ''
as $$
declare gate text := private.pin_first(pin);
begin
  if gate <> 'ok' then return gate; end if;
  return private.edit_bill_if_same(bill, lines, bill_note, discount, discount_seen, changes_seen);
end;
$$;

create function public.set_bill_discount(bill bigint, amount numeric, pin text)
returns text language plpgsql security invoker set search_path = ''
as $$
declare gate text := private.pin_first(pin);
begin
  if gate <> 'ok' then return gate; end if;
  return private.set_bill_discount(bill, amount);
end;
$$;


-- ===== 3. Signed in staff only =====
revoke execute on function public.edit_bill_if_same(bigint, jsonb, text, numeric, numeric, integer, text) from public, anon;
revoke execute on function public.set_bill_discount(bigint, numeric, text) from public, anon;
grant execute on function public.edit_bill_if_same(bigint, jsonb, text, numeric, numeric, integer, text) to authenticated;
grant execute on function public.set_bill_discount(bigint, numeric, text) to authenticated;


-- ===== 4. A discount keeps what the bill said before =====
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
  -- What the bill said before, as Update bill keeps it. The same discount
  -- again (a second tap) is no change.
  if given <> wanted.discount then
    insert into public.bill_edits (bill_id, edited_by, lines_before, note_before, discount_before)
    select bill, me, jsonb_agg(jsonb_build_object('kind', l.kind, 'item', l.item, 'amount', l.amount) order by l.id),
           wanted.note, wanted.discount
    from public.bill_lines l where l.bill_id = bill;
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
