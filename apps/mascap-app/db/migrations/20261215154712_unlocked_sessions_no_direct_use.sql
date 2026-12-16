-- =============================================================================
-- 20261215154712_unlocked_sessions_no_direct_use.sql
--
-- What this is: a rule on private.unlocked_sessions that refuses everybody,
-- written out, as on the births tables.
--
-- Why: the testing database's security check (2026-12-15) flagged the
-- table "RLS enabled, but no policies exist". Nothing could reach it
-- anyway; this says so in a way the check reads.
--
-- Rules: only the PIN lock's own functions (security definer) touch it.
--
-- Never: let a person read or change the list of unlocked sessions.
-- =============================================================================

create policy no_direct_use on private.unlocked_sessions
  for all to anon, authenticated using (false) with check (false);
