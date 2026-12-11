-- =============================================================================
-- 20261211124945_shifts.sql
--
-- What this is: shifts for everybody who is not an admin (request 311).
-- Each person says when their shift ends; near the end they End shift or
-- Extend shift (with their PIN); the admin sees extended shifts and Allows
-- them or Ends them; an ended person cannot get in until the admin Restarts
-- them. The system learns each person's pattern and the admin or matron
-- approves it.
--
-- Why: Anthony, 2026-12-11: "as long as the person is not admin, you should
-- ask them when is their session expiring... a grace of 1 hour... a button
-- to extend the shift and a button to end the shift... extend the shift...
-- asks them for their PIN... the admin should be able to... leave it
-- extended... [or] end that shift... if the admin stop it... they will not
-- have access again until admin will restart them... the admin cannot stop
-- any shift until the admin enter their own PIN." And: "when they click end
-- shift, then the system asks them when is the next shift going to start.
-- Then after 2 to 3 times, the system learns the pattern and it will not
-- ask them again... if they log in again [before 12 hours], the system sees
-- it as an extended shift." Decided the same day: "learn and approve".
--
-- Rules:
--   - A person reads their own shifts. The admin and the matron read all.
--   - Nobody writes a shift row directly. Every change goes through the
--     functions below, which check who is asking, in the database.
--   - Extend needs the person's own PIN. Allow, End and Restart need the
--     admin's own PIN. Approving a pattern is one tap (admin or matron).
--   - An admin ending a shift sets the person to not active, which every
--     rule in the database already refuses. Restart puts them back.
--   - A shift left open (phone off) closes itself 1 hour after its end.
--
-- Never: let a person end, allow or restart their own shift as admin, take
-- a staff id from the screen for "me", or let anybody be locked out by a
-- shift without an admin's PIN.
-- =============================================================================


-- ===== 1. "Stopped by the admin at the end of a shift" on the staff row =====
-- Kept apart from suspend, so the screens can show "Restart" for these.

alter table public.staff add column if not exists shift_stopped_at timestamptz;
grant select (shift_stopped_at) on public.staff to authenticated;


-- ===== 2. The shifts ========================================================

create table public.staff_shifts (
  id             bigint generated always as identity primary key,
  staff_id       uuid not null references public.staff (id),
  started_at     timestamptz not null default now(),
  -- When the person said the shift ends (or the new end after Extend).
  ends_at        timestamptz not null,
  -- Extended: they pressed Extend shift, came back before their rest was
  -- over, or chose a longer shift than their approved pattern.
  extended_at    timestamptz,
  extended_why   text check (extended_why in ('extended', 'back_early', 'longer')),
  -- What they said when they ended it: when the next shift starts.
  next_start_at  timestamptz,
  ended_at       timestamptz,
  ended_how      text check (ended_how in ('end_shift', 'sign_out', 'time_up', 'admin')),
  ended_by       uuid references public.staff (id),
  -- The admin's answer to an extended shift.
  decision       text check (decision in ('allowed', 'ended')),
  decided_by     uuid references public.staff (id),
  decided_at     timestamptz,
  check (ends_at > started_at),
  check ((ended_at is null) = (ended_how is null))
);

-- One open shift per person, at most.
create unique index staff_shifts_one_open_idx on public.staff_shifts (staff_id) where ended_at is null;
create index staff_shifts_staff_idx on public.staff_shifts (staff_id, started_at desc);

revoke all on public.staff_shifts from anon, authenticated;
alter table public.staff_shifts enable row level security;
grant select on public.staff_shifts to authenticated;


-- ===== 3. The approved patterns =============================================
-- One per person: how long they work, and how long they rest after.

create table public.shift_patterns (
  id           bigint generated always as identity primary key,
  staff_id     uuid not null unique references public.staff (id),
  hours_on     numeric(5, 2) not null check (hours_on > 0 and hours_on <= 96),
  hours_off    numeric(5, 2) not null check (hours_off >= 0 and hours_off <= 168),
  approved_by  uuid not null references public.staff (id),
  approved_at  timestamptz not null default now()
);

revoke all on public.shift_patterns from anon, authenticated;
alter table public.shift_patterns enable row level security;
grant select on public.shift_patterns to authenticated;


-- ===== 4. Who is asking =====================================================

-- The admin or the matron: they see everybody's shifts and approve patterns.
create function private.is_shift_supervisor()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.staff
    where id = (select auth.uid()) and is_active and (can_admin or role = 'matron')
  );
$$;

-- Does this person work shifts? Everybody active except an admin.
create function private.works_shifts(person uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.staff
    where id = person and is_active and not can_admin
  );
$$;

revoke execute on function private.is_shift_supervisor() from public, anon;
revoke execute on function private.works_shifts(uuid)    from public, anon;
grant  execute on function private.is_shift_supervisor() to authenticated;
grant  execute on function private.works_shifts(uuid)    to authenticated;

create policy staff_shifts_read on public.staff_shifts
  for select to authenticated
  using (
    staff_id = (select auth.uid()) and (select private.is_active_staff())
    or (select private.is_shift_supervisor())
  );

create policy shift_patterns_read on public.shift_patterns
  for select to authenticated
  using (
    staff_id = (select auth.uid()) and (select private.is_active_staff())
    or (select private.is_shift_supervisor())
  );


-- ===== 5. The activity log ==================================================

create trigger staff_shifts_activity
  after insert or update on public.staff_shifts
  for each row execute function private.write_activity();

create trigger shift_patterns_activity
  after insert or update on public.shift_patterns
  for each row execute function private.write_activity();


-- ===== 6. What the system has learned about a person ========================
-- From the REAL times, never what the person typed: each shift's length is
-- its real start to its real end, and the rest after it is the real gap to
-- the next shift's start. From the last 3 shifts that have a next one: if
-- the 3 lengths agree within 1 hour and the 3 rests agree within 1 hour,
-- that is their pattern. Otherwise nothing is learned yet. A shift the
-- admin ended does not count.

create function private.learned_pattern(person uuid, out hours_on numeric, out hours_off numeric)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  lengths numeric[];
  rests   numeric[];
begin
  select array_agg(len), array_agg(rest) into lengths, rests
  from (
    select extract(epoch from (this_shift.ended_at - this_shift.started_at)) / 3600 as len,
           extract(epoch from (next_shift.started_at - this_shift.ended_at)) / 3600 as rest
    from public.staff_shifts this_shift
    cross join lateral (
      select started_at from public.staff_shifts later
      where later.staff_id = person and later.started_at >= this_shift.ended_at
        and later.ended_how is distinct from 'admin'
      order by later.started_at
      limit 1
    ) next_shift
    where this_shift.staff_id = person and this_shift.ended_at is not null
      and this_shift.ended_how <> 'admin'
    order by this_shift.ended_at desc
    limit 3
  ) last_three;

  if coalesce(array_length(lengths, 1), 0) < 3 then
    return;
  end if;
  if (select max(x) - min(x) from unnest(lengths) x) > 1
     or (select max(x) - min(x) from unnest(rests) x) > 1 then
    return;
  end if;
  hours_on  := round((select avg(x) from unnest(lengths) x) * 2) / 2;
  hours_off := round((select avg(x) from unnest(rests) x) * 2) / 2;
end;
$$;

-- The rest a person takes after a shift: approved, else learned, else 12.
create function private.rest_hours(person uuid)
returns numeric
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
    (select hours_off from public.shift_patterns where staff_id = person),
    (select hours_off from private.learned_pattern(person)),
    12
  );
$$;

-- A shift left open more than 1 hour past its end (phone off, tab shut)
-- closed itself at that hour. Called before every read or change.
create function private.close_stale_shift(person uuid)
returns void
language sql
security definer
set search_path = ''
as $$
  update public.staff_shifts
  set ended_at = ends_at + interval '1 hour', ended_how = 'time_up'
  where staff_id = person and ended_at is null and ends_at + interval '1 hour' < now();
$$;

revoke execute on function private.learned_pattern(uuid)   from public, anon, authenticated;
revoke execute on function private.rest_hours(uuid)        from public, anon, authenticated;
revoke execute on function private.close_stale_shift(uuid) from public, anon, authenticated;


-- ===== 7. My shift: what the app asks at sign in and every few minutes =====
-- needs_shift: false for an admin. open: the shift now, or null.
-- ask_next: whether End shift must ask when the next shift starts.

create function private.my_shift()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  me_id    uuid := (select auth.uid());
  open_row public.staff_shifts;
  learned  record;
begin
  if not (select private.is_active_staff()) then
    raise exception 'Not signed in as active staff' using errcode = '42501';
  end if;
  if not private.works_shifts(me_id) then
    return jsonb_build_object('needs_shift', false);
  end if;

  perform private.close_stale_shift(me_id);
  select * into open_row from public.staff_shifts where staff_id = me_id and ended_at is null;
  select * into learned from private.learned_pattern(me_id);

  return jsonb_build_object(
    'needs_shift', true,
    'open', case when open_row.id is null then null else jsonb_build_object(
      'id', open_row.id,
      'started_at', open_row.started_at,
      'ends_at', open_row.ends_at,
      'extended', open_row.extended_at is not null and open_row.decision is distinct from 'allowed'
    ) end,
    'ask_next', learned.hours_off is null
      and not exists (select 1 from public.shift_patterns where staff_id = me_id),
    'usual_hours', coalesce(
      (select hours_on from public.shift_patterns where staff_id = me_id),
      learned.hours_on
    )
  );
end;
$$;


-- ===== 8. Start my shift ====================================================
-- Answers: started, already (one is open), not_needed (an admin),
-- bad_time (the end is under 15 minutes away or over 96 hours away).

create function private.start_my_shift(shift_ends timestamptz)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  me_id     uuid := (select auth.uid());
  last_end  timestamptz;
  approved  numeric;
  why       text;
begin
  if not (select private.is_active_staff()) then
    raise exception 'Not signed in as active staff' using errcode = '42501';
  end if;
  if not private.works_shifts(me_id) then
    return 'not_needed';
  end if;
  if shift_ends is null or shift_ends < now() + interval '15 minutes'
     or shift_ends > now() + interval '96 hours' then
    return 'bad_time';
  end if;

  -- Two taps at once: the second waits here, then finds the first.
  perform pg_advisory_xact_lock(hashtext('shift:' || me_id::text));
  perform private.close_stale_shift(me_id);
  if exists (select 1 from public.staff_shifts where staff_id = me_id and ended_at is null) then
    return 'already';
  end if;

  -- Back before the rest was over: counts as extended. A shift the admin
  -- ended does not count, because the admin restarted them on purpose.
  select ended_at into last_end from public.staff_shifts
  where staff_id = me_id and ended_how <> 'admin'
  order by ended_at desc limit 1;
  if last_end is not null and last_end > now() - make_interval(secs => private.rest_hours(me_id) * 3600) then
    why := 'back_early';
  end if;

  -- Longer than the approved pattern (15 minutes allowed either way).
  select hours_on into approved from public.shift_patterns where staff_id = me_id;
  if why is null and approved is not null
     and shift_ends > now() + make_interval(secs => approved * 3600 + 900) then
    why := 'longer';
  end if;

  insert into public.staff_shifts (staff_id, ends_at, extended_at, extended_why)
  values (me_id, shift_ends, case when why is null then null else now() end, why);
  return 'started';
end;
$$;


-- ===== 9. Extend my shift (my own PIN) ======================================
-- Answers: done, wrong_pin, locked, no_shift, bad_time, too_soon (a second
-- extend within 30 seconds: a double tap).

create function private.extend_my_shift(shift_ends timestamptz, pin text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  me_id       uuid := (select auth.uid());
  open_row    public.staff_shifts;
  pin_answer  text;
begin
  if not (select private.is_active_staff()) then
    raise exception 'Not signed in as active staff' using errcode = '42501';
  end if;

  pin_answer := private.check_my_pin(pin);
  if pin_answer <> 'ok' then
    return case pin_answer when 'locked' then 'locked' else 'wrong_pin' end;
  end if;

  perform pg_advisory_xact_lock(hashtext('shift:' || me_id::text));
  perform private.close_stale_shift(me_id);
  select * into open_row from public.staff_shifts where staff_id = me_id and ended_at is null;
  if open_row.id is null then
    return 'no_shift';
  end if;
  if open_row.extended_why = 'extended' and open_row.extended_at > now() - interval '30 seconds' then
    return 'too_soon';
  end if;
  if shift_ends is null or shift_ends <= open_row.ends_at
     or shift_ends < now() + interval '15 minutes'
     or shift_ends > now() + interval '96 hours' then
    return 'bad_time';
  end if;

  -- A new extension goes back to the admin, even if one was allowed before.
  update public.staff_shifts
  set ends_at = shift_ends, extended_at = now(), extended_why = 'extended',
      decision = null, decided_by = null, decided_at = null
  where id = open_row.id;
  return 'done';
end;
$$;


-- ===== 10. End my shift =====================================================
-- how: end_shift (the button), sign_out (Sign out), time_up (the grace ran
-- out). End shift must say when the next shift starts until the pattern is
-- known; Sign out may skip it. Answers: done, no_shift, need_next, bad_time.

create function private.end_my_shift(how text, next_start timestamptz)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  me_id     uuid := (select auth.uid());
  open_id   bigint;
  knows_it  boolean;
begin
  if not (select private.is_active_staff()) then
    raise exception 'Not signed in as active staff' using errcode = '42501';
  end if;
  if how is null or how not in ('end_shift', 'sign_out', 'time_up') then
    raise exception 'Unknown way to end a shift' using errcode = '22023';
  end if;
  if next_start is not null and (next_start <= now() or next_start > now() + interval '14 days') then
    return 'bad_time';
  end if;

  perform pg_advisory_xact_lock(hashtext('shift:' || me_id::text));
  perform private.close_stale_shift(me_id);
  select id into open_id from public.staff_shifts where staff_id = me_id and ended_at is null;
  if open_id is null then
    return 'no_shift';
  end if;

  knows_it := exists (select 1 from public.shift_patterns where staff_id = me_id)
              or (select hours_off from private.learned_pattern(me_id)) is not null;
  if how = 'end_shift' and next_start is null and not knows_it then
    return 'need_next';
  end if;

  update public.staff_shifts
  set ended_at = now(), ended_how = how, ended_by = me_id, next_start_at = next_start
  where id = open_id;
  return 'done';
end;
$$;


-- ===== 11. The admin: Allow or End an extended shift (admin PIN) ===========
-- Answers: done, wrong_pin, locked, not_yourself, no_shift (closed already),
-- not_extended. End closes the shift and stops the person until Restart.

create function private.decide_shift(shift_id bigint, choice text, pin text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  me_id       uuid := (select auth.uid());
  target      public.staff_shifts;
  pin_answer  text;
begin
  if not (select private.is_admin()) then
    raise exception 'Only an admin can decide a shift' using errcode = '42501';
  end if;
  if choice is null or choice not in ('allow', 'end') then
    raise exception 'Unknown choice' using errcode = '22023';
  end if;

  pin_answer := private.check_my_pin(pin);
  if pin_answer <> 'ok' then
    return case pin_answer when 'locked' then 'locked' else 'wrong_pin' end;
  end if;

  select * into target from public.staff_shifts where id = shift_id;
  if target.id is null then
    return 'no_shift';
  end if;
  if target.staff_id = me_id then
    return 'not_yourself';
  end if;

  -- Two admins at once: the second waits, then finds it decided.
  perform pg_advisory_xact_lock(hashtext('shift:' || target.staff_id::text));
  perform private.close_stale_shift(target.staff_id);
  select * into target from public.staff_shifts where id = shift_id;
  if target.ended_at is not null then
    return 'no_shift';
  end if;
  if target.extended_at is null or target.decision = 'allowed' then
    return 'not_extended';
  end if;

  if choice = 'allow' then
    update public.staff_shifts
    set decision = 'allowed', decided_by = me_id, decided_at = now()
    where id = shift_id;
  else
    update public.staff_shifts
    set decision = 'ended', decided_by = me_id, decided_at = now(),
        ended_at = now(), ended_how = 'admin', ended_by = me_id
    where id = shift_id;
    update public.staff
    set is_active = false, shift_stopped_at = now()
    where id = target.staff_id and not can_admin;
  end if;
  return 'done';
end;
$$;


-- ===== 12. The admin: Restart a person stopped at the end of a shift =======
-- Answers: done, wrong_pin, locked, already (not stopped by a shift).

create function private.restart_after_shift(person uuid, pin text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  pin_answer  text;
begin
  if not (select private.is_admin()) then
    raise exception 'Only an admin can restart a person' using errcode = '42501';
  end if;

  pin_answer := private.check_my_pin(pin);
  if pin_answer <> 'ok' then
    return case pin_answer when 'locked' then 'locked' else 'wrong_pin' end;
  end if;

  perform pg_advisory_xact_lock(hashtext('shift:' || person::text));
  update public.staff
  set is_active = true, shift_stopped_at = null
  where id = person and shift_stopped_at is not null and revoked_at is null;
  if not found then
    return 'already';
  end if;
  return 'done';
end;
$$;


-- ===== 13. Patterns: what the system suggests, and approving one ===========
-- Suggestions: each person who works shifts, has a learned pattern, and has
-- no approved one (or an approved one that differs by over 1 hour).

create function private.shift_suggestions()
returns table (staff_id uuid, full_name text, hours_on numeric, hours_off numeric)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (select private.is_shift_supervisor()) then
    raise exception 'Only an admin or the matron can see shift patterns' using errcode = '42501';
  end if;
  return query
    select s.id, s.full_name, learned.hours_on, learned.hours_off
    from public.staff s
    cross join lateral private.learned_pattern(s.id) learned
    left join public.shift_patterns p on p.staff_id = s.id
    where s.is_active and not s.can_admin and learned.hours_on is not null
      and (p.id is null
           or abs(p.hours_on - learned.hours_on) > 1
           or abs(p.hours_off - learned.hours_off) > 1)
    order by s.full_name;
end;
$$;

-- Approve (or change) a person's pattern. Answers: done, not_shift_staff.
create function private.approve_shift_pattern(person uuid, work_hours numeric, rest_hours numeric)
returns text
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not (select private.is_shift_supervisor()) then
    raise exception 'Only an admin or the matron can approve a pattern' using errcode = '42501';
  end if;
  if not private.works_shifts(person) then
    return 'not_shift_staff';
  end if;
  insert into public.shift_patterns (staff_id, hours_on, hours_off, approved_by)
  values (person, work_hours, rest_hours, (select auth.uid()))
  on conflict (staff_id) do update
    set hours_on = excluded.hours_on, hours_off = excluded.hours_off,
        approved_by = excluded.approved_by, approved_at = now();
  return 'done';
end;
$$;


-- ===== 14. What the app may call ============================================
-- The private workers are reached only through these thin doors.

revoke execute on function private.my_shift()                                   from public, anon;
revoke execute on function private.start_my_shift(timestamptz)                  from public, anon;
revoke execute on function private.extend_my_shift(timestamptz, text)           from public, anon;
revoke execute on function private.end_my_shift(text, timestamptz)              from public, anon;
revoke execute on function private.decide_shift(bigint, text, text)             from public, anon;
revoke execute on function private.restart_after_shift(uuid, text)              from public, anon;
revoke execute on function private.shift_suggestions()                          from public, anon;
revoke execute on function private.approve_shift_pattern(uuid, numeric, numeric) from public, anon;
grant  execute on function private.my_shift()                                   to authenticated;
grant  execute on function private.start_my_shift(timestamptz)                  to authenticated;
grant  execute on function private.extend_my_shift(timestamptz, text)           to authenticated;
grant  execute on function private.end_my_shift(text, timestamptz)              to authenticated;
grant  execute on function private.decide_shift(bigint, text, text)             to authenticated;
grant  execute on function private.restart_after_shift(uuid, text)              to authenticated;
grant  execute on function private.shift_suggestions()                          to authenticated;
grant  execute on function private.approve_shift_pattern(uuid, numeric, numeric) to authenticated;

create function public.my_shift()
returns jsonb language sql security invoker set search_path = ''
as $$ select private.my_shift(); $$;

create function public.start_my_shift(shift_ends timestamptz)
returns text language sql security invoker set search_path = ''
as $$ select private.start_my_shift(shift_ends); $$;

create function public.extend_my_shift(shift_ends timestamptz, pin text)
returns text language sql security invoker set search_path = ''
as $$ select private.extend_my_shift(shift_ends, pin); $$;

create function public.end_my_shift(how text, next_start timestamptz default null)
returns text language sql security invoker set search_path = ''
as $$ select private.end_my_shift(how, next_start); $$;

create function public.decide_shift(shift_id bigint, choice text, pin text)
returns text language sql security invoker set search_path = ''
as $$ select private.decide_shift(shift_id, choice, pin); $$;

create function public.restart_after_shift(person uuid, pin text)
returns text language sql security invoker set search_path = ''
as $$ select private.restart_after_shift(person, pin); $$;

create function public.shift_suggestions()
returns table (staff_id uuid, full_name text, hours_on numeric, hours_off numeric)
language sql security invoker set search_path = ''
as $$ select * from private.shift_suggestions(); $$;

create function public.approve_shift_pattern(person uuid, work_hours numeric, rest_hours numeric)
returns text language sql security invoker set search_path = ''
as $$ select private.approve_shift_pattern(person, work_hours, rest_hours); $$;

revoke execute on function public.my_shift()                                   from public, anon;
revoke execute on function public.start_my_shift(timestamptz)                  from public, anon;
revoke execute on function public.extend_my_shift(timestamptz, text)           from public, anon;
revoke execute on function public.end_my_shift(text, timestamptz)              from public, anon;
revoke execute on function public.decide_shift(bigint, text, text)             from public, anon;
revoke execute on function public.restart_after_shift(uuid, text)              from public, anon;
revoke execute on function public.shift_suggestions()                          from public, anon;
revoke execute on function public.approve_shift_pattern(uuid, numeric, numeric) from public, anon;
grant  execute on function public.my_shift()                                   to authenticated;
grant  execute on function public.start_my_shift(timestamptz)                  to authenticated;
grant  execute on function public.extend_my_shift(timestamptz, text)           to authenticated;
grant  execute on function public.end_my_shift(text, timestamptz)              to authenticated;
grant  execute on function public.decide_shift(bigint, text, text)             to authenticated;
grant  execute on function public.restart_after_shift(uuid, text)              to authenticated;
grant  execute on function public.shift_suggestions()                          to authenticated;
grant  execute on function public.approve_shift_pattern(uuid, numeric, numeric) to authenticated;
