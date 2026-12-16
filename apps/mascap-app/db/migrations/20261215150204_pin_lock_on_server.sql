-- =============================================================================
-- 20261215150204_pin_lock_on_server.sql
--
-- What this is: the PIN lock, checked by the database as well as by the
-- phone (request 328). Each sign in (one session on one device) is
-- "unlocked" in the database only after its PIN was typed. Every call to
-- the database through the app's door is refused while that session is
-- locked, except the few calls the sign in and lock screens need.
--
-- Why: the attack test (request 327c, 2026-12-15) found the lock lived only
-- on the phone, so somebody holding an unlocked staff phone who knows the
-- browser's tools could switch it off. Anthony, 2026-12-15: "Will that make
-- it more secure? If yes then do that."
--
-- Rules:
--   - Typing the right PIN, or setting a PIN, unlocks this session for 20
--     minutes. While the app is in use it says "seen" every 3 minutes, which
--     keeps the session unlocked. Locking or signing out ("end") locks it
--     at once. A phone put away for more than 20 minutes is locked here too.
--   - The check runs before every call through the app's door (PostgREST's
--     pre-request), so no read rule had to change.
--   - Calls without a signed in person (anon) and the hospital's own jobs
--     (service_role) are not touched.
--   - The PIN functions Anthony built are not changed: only their public
--     doors gain one line each.
--
-- Never: let a locked session read or save a patient's record.
-- =============================================================================


-- ===== 1. Which sessions are unlocked =====
-- One row per signed in session (session_id from the sign in token).

create table private.unlocked_sessions (
  session_id     uuid primary key,
  staff_id       uuid not null references public.staff (id) on delete cascade,
  unlocked_until timestamptz not null
);

revoke all on table private.unlocked_sessions from public, anon, authenticated;
alter table private.unlocked_sessions enable row level security;
-- No policy: only the functions below (security definer) touch it.


-- ===== 2. This session's id =====
-- Read straight from the token, so it works the same in the tests.

create function private.my_session_id()
returns uuid
language sql
stable
set search_path = ''
as $$
  select nullif(
    nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'session_id',
    ''
  )::uuid;
$$;

revoke execute on function private.my_session_id() from public, anon;
grant  execute on function private.my_session_id() to authenticated;


-- ===== 3. Unlock, keep unlocked, lock =====

create function private.unlock_my_session()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  this_session uuid := private.my_session_id();
begin
  if me is null or this_session is null then
    return;
  end if;
  insert into private.unlocked_sessions (session_id, staff_id, unlocked_until)
  values (this_session, me, now() + interval '20 minutes')
  on conflict (session_id) do update
    set staff_id = excluded.staff_id, unlocked_until = excluded.unlocked_until;
  -- Old rows are cleared as we go, so the table stays small.
  delete from private.unlocked_sessions where unlocked_until < now() - interval '1 day';
end;
$$;

-- Keeps an unlocked session unlocked. A session already locked stays locked.
create function private.keep_my_session_unlocked()
returns void
language sql
security definer
set search_path = ''
as $$
  update private.unlocked_sessions
  set unlocked_until = now() + interval '20 minutes'
  where session_id = private.my_session_id()
    and staff_id = (select auth.uid())
    and unlocked_until > now();
$$;

create function private.lock_my_session()
returns void
language sql
security definer
set search_path = ''
as $$
  delete from private.unlocked_sessions
  where session_id = private.my_session_id();
$$;

revoke execute on function private.unlock_my_session()        from public, anon;
revoke execute on function private.keep_my_session_unlocked() from public, anon;
revoke execute on function private.lock_my_session()          from public, anon;
grant  execute on function private.unlock_my_session()        to authenticated;
grant  execute on function private.keep_my_session_unlocked() to authenticated;
grant  execute on function private.lock_my_session()          to authenticated;


-- ===== 4. Is this session unlocked? =====

create function private.my_session_is_unlocked()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from private.unlocked_sessions
    where session_id = private.my_session_id()
      and staff_id = (select auth.uid())
      and unlocked_until > now()
  );
$$;

revoke execute on function private.my_session_is_unlocked() from public, anon;
grant  execute on function private.my_session_is_unlocked() to authenticated;


-- ===== 5. The PIN doors unlock, the presence door keeps or locks =====
-- Each public door calls Anthony's private function exactly as before, then
-- does one more thing.

create or replace function public.check_my_pin(pin text)
returns text
language plpgsql
security invoker
set search_path = ''
as $$
declare
  answer text;
begin
  answer := private.check_my_pin(pin);
  if answer = 'ok' then
    perform private.unlock_my_session();
  end if;
  return answer;
end;
$$;

create or replace function public.set_my_pin(pin text)
returns void
language plpgsql
security invoker
set search_path = ''
as $$
begin
  perform private.set_my_pin(pin);
  -- A PIN was just set after an email code: this session is unlocked.
  perform private.unlock_my_session();
end;
$$;

create or replace function public.note_presence(kind text)
returns void
language plpgsql
security invoker
set search_path = ''
as $$
begin
  perform private.note_presence(kind);
  if kind = 'seen' then
    perform private.keep_my_session_unlocked();
  elsif kind = 'end' then
    perform private.lock_my_session();
  end if;
end;
$$;

revoke execute on function public.check_my_pin(text)  from public, anon;
revoke execute on function public.set_my_pin(text)    from public, anon;
revoke execute on function public.note_presence(text) from public, anon;
grant  execute on function public.check_my_pin(text)  to authenticated;
grant  execute on function public.set_my_pin(text)    to authenticated;
grant  execute on function public.note_presence(text) to authenticated;


-- ===== 6. The check before every call =====
-- PostgREST runs this before each request. A signed in person whose
-- session is locked is refused with 423 ("Locked"), and the app shows the
-- PIN screen. The sign in and lock screens' own calls are let through.
-- It sits in public, as security invoker, because PostgREST runs it as
-- every caller, anon included, and anon may not use the private schema.
-- Anon and the hospital's own jobs leave at the first check, before any
-- private function is touched.

create function public.check_request()
returns void
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
  claims jsonb := nullif(current_setting('request.jwt.claims', true), '')::jsonb;
  asked text := coalesce(current_setting('request.path', true), '');
begin
  -- Only a signed in person is checked.
  if coalesce(claims ->> 'role', '') <> 'authenticated' then
    return;
  end if;

  -- What the sign in and lock screens need before the PIN is typed.
  if asked in (
    '/staff',
    '/rpc/check_my_pin',
    '/rpc/set_my_pin',
    '/rpc/my_pin_state',
    '/rpc/i_have_a_pin',
    '/rpc/accept_my_invite',
    '/rpc/agree_to_terms',
    '/rpc/note_presence',
    '/rpc/forget_push_device'
  ) then
    return;
  end if;

  if not private.my_session_is_unlocked() then
    raise sqlstate 'PT423' using message = 'locked';
  end if;
end;
$$;

revoke execute on function public.check_request() from public;
grant  execute on function public.check_request() to anon, authenticated, service_role;

alter role authenticator set pgrst.db_pre_request = 'public.check_request';
notify pgrst, 'reload config';
