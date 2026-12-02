-- =============================================================================
-- 20261202125414_debt_touches_policy.sql
--
-- What this is: an explicit "nobody" rule on public.debt_touches.
--
-- Why: the testing project's security check (request 273, 276) flagged the table
-- as "RLS enabled, no policy". It was meant: only the debt functions read or
-- write it. Saying so in a rule is clearer than silence, and clears the warning.
--
-- Rules:
--   - The rule refuses everything for signed in staff, as the missing grant
--     already does. The functions (security definer) are not affected.
--
-- Never: open this table to anybody.
-- =============================================================================

create policy debt_touches_nobody on public.debt_touches
  for all to authenticated
  using (false)
  with check (false);
