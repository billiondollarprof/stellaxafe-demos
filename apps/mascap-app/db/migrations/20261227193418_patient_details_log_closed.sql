-- =============================================================================
-- 20261227193418_patient_details_log_closed.sql
--
-- What this is: a rule on the log of patient edits that says no to everybody.
--
-- Why: the table made by 20261227185513 already refuses direct use, because
-- nobody holds a right on it. Supabase's security check also asks for a rule
-- on every table with RLS, and went red without one (2026-12-27, request
-- 373). The other closed tables, births for example, carry the same rule.
--
-- Never: open the log. It is read through public.patient_details_log only.
-- =============================================================================

create policy no_direct_use on public.patient_details_edits
  for all to anon, authenticated using (false) with check (false);
