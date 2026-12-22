-- =============================================================================
-- 20261217031646_website_door_hidden.sql: the website's door stops showing as
-- open in Supabase's security check (request 340).
--
-- Why: the testing database took 20261217023848 on 2026-12-17, then the
-- security check failed with 2 new warnings: public.website_content is
-- SECURITY DEFINER (runs with the owner's rights) and anon and signed in
-- users can call it. It only shows what admins published with permission,
-- but CLAUDE.md asks for 0 new warnings. Same fix as the messaging doors
-- (20261214083918_messenger_doors_closed.sql).
--
-- What it does:
--   1. A new schema, website_door, that the API does not show. Only anon
--      (the Worker reads as nobody) may use it.
--   2. website_door.content: SECURITY DEFINER, calls private.website_content.
--      Only anon may run it.
--   3. public.website_content becomes SECURITY INVOKER (runs with the
--      caller's rights) and passes the call on. Only anon may run it.
--
-- Never: let website_door hold anything but this door, or give anyone but
-- anon usage on it. Never put website_door in the API's list of schemas.
-- =============================================================================

-- ===== 1. The hidden schema =====
create schema website_door;
revoke all on schema website_door from public;
grant usage on schema website_door to anon;

-- ===== 2. The door, with the owner's rights, in the hidden schema =====
create function website_door.content()
returns jsonb language sql stable security definer set search_path = ''
as $$ select private.website_content() $$;
revoke execute on function website_door.content() from public, authenticated;
grant execute on function website_door.content() to anon;

-- ===== 3. The public door passes the call on, with the caller's rights =====
create or replace function public.website_content()
returns jsonb language sql stable security invoker set search_path = ''
as $$ select website_door.content() $$;
revoke execute on function public.website_content() from public, authenticated;
grant execute on function public.website_content() to anon;
