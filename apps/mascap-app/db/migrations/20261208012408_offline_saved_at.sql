-- =============================================================================
-- 20261208012408_offline_saved_at.sql
--
-- What this is: the time an entry was first saved on a device with no
-- network, kept on its History line, so History can say "saved on the
-- device at 10:02, reached the server at 10:41".
--
-- Why: Anthony, 2026-12-08 (request 296): "history is not really showing
-- when it's uploaded... does it now say when the thing was uploaded
-- eventually? The history doesn't tell the admin that." His yes the same
-- day: "Yes, on both. Just be careful."
--
-- Rules:
--   - One new empty column on the activity log. Nothing else in the log
--     changes: who, what and the arrival time stay as the database wrote
--     them.
--   - Only mark_offline_save fills it, only on the person's own insert
--     line from the last day, only once, and only with a time before the
--     line arrived and no more than 30 days before it.
--   - Reading it follows the activity log's own rule (the logs permission).
--
-- Never: let anybody change another person's line, change a line twice, or
-- touch any other column of the activity log.
-- =============================================================================


-- ===== 1. The column (empty for every line already there) =====

alter table public.activity_log
  add column saved_on_device_at timestamptz;

comment on column public.activity_log.saved_on_device_at is
  'When the entry was saved on a device with no network; happened_at is when it reached the server (request 296).';


-- ===== 2. Mark my own line as saved on the device first =====
-- Answers true when a line was marked, false when there was nothing to mark
-- (already marked, too old, not mine, or a time that cannot be right).

create function private.mark_offline_save(tbl text, rid text, saved_at timestamptz)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  line_id bigint;
begin
  if me is null or not (select private.is_active_staff()) then
    raise exception 'Only active staff can do this' using errcode = '42501';
  end if;

  -- My newest unmarked insert line for that record, from the last day.
  select l.id into line_id
  from public.activity_log l
  where l.actor_id = me
    and l.action = 'insert'
    and l.table_name = tbl
    and l.record_id = rid
    and l.saved_on_device_at is null
    and l.happened_at > now() - interval '1 day'
  order by l.id desc
  limit 1
  for update;

  if line_id is null then
    return false;
  end if;

  update public.activity_log l
  set saved_on_device_at = saved_at
  where l.id = line_id
    and saved_at < l.happened_at
    and saved_at > l.happened_at - interval '30 days';

  return found;
end;
$$;

revoke execute on function private.mark_offline_save(text, text, timestamptz) from public, anon;
grant  execute on function private.mark_offline_save(text, text, timestamptz) to authenticated;

create function public.mark_offline_save(tbl text, rid text, saved_at timestamptz)
returns boolean
language sql
set search_path = ''
as $$ select private.mark_offline_save(tbl, rid, saved_at); $$;

revoke execute on function public.mark_offline_save(text, text, timestamptz) from public, anon;
grant  execute on function public.mark_offline_save(text, text, timestamptz) to authenticated;
