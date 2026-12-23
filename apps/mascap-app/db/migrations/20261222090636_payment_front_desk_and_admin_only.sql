-- =============================================================================
-- 20261222090636_payment_front_desk_and_admin_only.sql
--
-- What this is: private.can_take_payment() now says yes only to the Front Desk
-- role and the Admin role. Before, it also said yes to anybody with admin
-- access (can_admin), so a doctor, nurse, matron, pharmacist or lab person who
-- also had admin access could take payment. No table changes.
--
-- Why: Anthony, 2026-12-22 (request 353): "the only person that can take
-- payment is front desk and someone that is admin only. Even if the person is
-- a doctor, nurse, matron, but they have admin role, they should not be able
-- to take payment. Laboratory, nobody. Pharmacy, nobody." An Accountant role
-- is for later, when a hospital has an accounts department.
--
-- Rules:
--   - Yes: an active member of staff whose role is front_desk or admin.
--   - No: every other role, whatever other access they hold.
--   - Everything that asks this question (payments, bills, price changes,
--     the debts list) follows, because it all calls this one function.
--
-- Never: let a person who works with patients take payment through admin
-- access alone.
-- =============================================================================

create or replace function private.can_take_payment()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.staff
    where id = (select auth.uid()) and is_active and role in ('front_desk', 'admin')
  );
$$;

revoke execute on function private.can_take_payment() from public, anon;
grant  execute on function private.can_take_payment() to authenticated;
