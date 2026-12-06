-- =============================================================================
-- 20261206165911_revoke_debt_helpers.sql
--
-- What this is: takes away signed in staff's right to run the four debt
-- helper functions directly. Only the guarded debt functions use them.
--
-- Why: request 284 (2026-12-06), the security cross-check. The helpers
-- (private.admission_balance, debt_stays, debt_items, debt_summary) have no
-- permission check of their own, because only outstanding_debts,
-- debt_detail and write_off_debt call them, and those check permission
-- first. The private schema is not reachable from outside, but a right
-- nobody needs is a right to take away. Anthony, 2026-12-06: "The 4 lines
-- SQL, you have my yes on that."
--
-- Rules:
--   - The guarded functions still work: they run as their owner
--     (security definer), and the owner keeps the right.
--   - Nothing else changes.
--
-- Never: give these helpers back to anon or authenticated. A screen that
-- needs a balance goes through a guarded function.
-- =============================================================================


-- ===== 1. Take the right away =====

revoke execute on function private.admission_balance(bigint) from authenticated;
revoke execute on function private.debt_stays() from authenticated;
revoke execute on function private.debt_items() from authenticated;
revoke execute on function private.debt_summary() from authenticated;
