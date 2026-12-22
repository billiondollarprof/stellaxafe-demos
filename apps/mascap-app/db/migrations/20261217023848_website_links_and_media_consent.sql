-- =============================================================================
-- 20261217023848_website_links_and_media_consent.sql
--
-- What this is: request 340, slice 1. The hospital's website
-- (web.rhemamedical.app) shows what an admin publishes in the app, Website:
-- video links for Testimonials and for "Life at the hospital", written
-- testimonials, and the address of the posting platform (Buffer) the matron
-- opens from the app. And a new consent on a patient's record: consent to be
-- filmed for the hospital's social media.
--
-- Why: Anthony, 2026-12-16 and 17: "the website is controlled from the
-- app... anybody with the admin access can go to and upload testimonials";
-- "put some links of her videos on TikTok that will display at the
-- testimonial section... a section of more like snippet of what's happening
-- in the hospital"; "put permission to post video on socials inside the
-- patient's record... under the same place where we had one consent for
-- operation". His yes to the plan and this batch, 2026-12-17, including the
-- new consent (Nigeria Data Protection Act 2023).
--
-- Rules:
--   - Links, words and the Buffer address: only an admin adds or removes
--     them, through the functions below; nothing is ever deleted (removed
--     keeps who and when). Each needs the tick "The person gave written
--     permission".
--   - The public (the website) reads only public.website_content(): what is
--     published and not removed, without who added it.
--   - media_consents follows operation_consents exactly: medical staff with
--     the record open read and write it; void with a reason, never delete.
--
-- Never: give the public anything from a patient's file, a staff name, or
-- a removed item.
-- =============================================================================


-- ===== 1. Video links on the website =====
create table public.website_links (
  id                 bigint generated always as identity primary key,
  section            text not null check (section in ('testimonials', 'life')),
  link               text not null check (link ~ '^https://' and length(link) <= 500),
  title              text check (title is null or length(trim(title)) between 2 and 120),
  permission_ticked  boolean not null check (permission_ticked),
  added_by           uuid not null references public.staff (id),
  added_at           timestamptz not null default now(),
  removed_at         timestamptz,
  removed_by         uuid references public.staff (id)
);
revoke all on public.website_links from anon, authenticated;
alter table public.website_links enable row level security;
grant select on public.website_links to authenticated;
create policy website_links_admin_read on public.website_links
  for select to authenticated using ((select private.is_admin()));


-- ===== 2. Written testimonials =====
create table public.website_words (
  id                 bigint generated always as identity primary key,
  -- The name as the person agreed it would show, e.g. "Mrs Ada O."
  shown_name         text not null check (length(trim(shown_name)) between 2 and 80),
  words              text not null check (length(trim(words)) between 5 and 600),
  permission_ticked  boolean not null check (permission_ticked),
  added_by           uuid not null references public.staff (id),
  added_at           timestamptz not null default now(),
  removed_at         timestamptz,
  removed_by         uuid references public.staff (id)
);
revoke all on public.website_words from anon, authenticated;
alter table public.website_words enable row level security;
grant select on public.website_words to authenticated;
create policy website_words_admin_read on public.website_words
  for select to authenticated using ((select private.is_admin()));


-- ===== 3. The website's settings: one row, the posting platform address =====
create table public.website_settings (
  id                  boolean primary key default true check (id),
  posting_platform    text check (posting_platform is null
                        or (posting_platform ~ '^https://' and length(posting_platform) <= 500)),
  changed_by          uuid references public.staff (id),
  changed_at          timestamptz not null default now()
);
revoke all on public.website_settings from anon, authenticated;
alter table public.website_settings enable row level security;
grant select on public.website_settings to authenticated;
-- Every admin reads it (the button); only the functions below change it.
create policy website_settings_admin_read on public.website_settings
  for select to authenticated using ((select private.is_admin()));
insert into public.website_settings (id) values (true);


-- ===== 4. The admin's doors: add, remove, the platform address =====

create function private.website_add_link(section text, link text, title text, permission boolean)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  made bigint;
begin
  if not (select private.is_admin()) then
    raise exception 'Only an admin changes the website' using errcode = '42501';
  end if;
  if permission is not true then
    raise exception 'The person''s written permission is needed' using errcode = '22023';
  end if;
  insert into public.website_links (section, link, title, permission_ticked, added_by)
  values (section, trim(link), nullif(trim(coalesce(title, '')), ''), true, (select auth.uid()))
  returning id into made;
  insert into public.activity_log (actor_id, action, table_name, record_id)
  values ((select auth.uid()), 'insert', 'website_links', made::text);
  return made;
end;
$$;

create function private.website_add_words(shown_name text, words text, permission boolean)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  made bigint;
begin
  if not (select private.is_admin()) then
    raise exception 'Only an admin changes the website' using errcode = '42501';
  end if;
  if permission is not true then
    raise exception 'The person''s written permission is needed' using errcode = '22023';
  end if;
  insert into public.website_words (shown_name, words, permission_ticked, added_by)
  values (trim(shown_name), trim(words), true, (select auth.uid()))
  returning id into made;
  insert into public.activity_log (actor_id, action, table_name, record_id)
  values ((select auth.uid()), 'insert', 'website_words', made::text);
  return made;
end;
$$;

-- kind: 'link' or 'words'. Answers 'removed' or 'already'.
create function private.website_remove(kind text, item bigint)
returns text
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not (select private.is_admin()) then
    raise exception 'Only an admin changes the website' using errcode = '42501';
  end if;
  if kind = 'link' then
    update public.website_links set removed_at = now(), removed_by = (select auth.uid())
    where id = item and removed_at is null;
  elsif kind = 'words' then
    update public.website_words set removed_at = now(), removed_by = (select auth.uid())
    where id = item and removed_at is null;
  else
    raise exception 'Unknown kind' using errcode = '22023';
  end if;
  if not found then
    return 'already';
  end if;
  insert into public.activity_log (actor_id, action, table_name, record_id, changed_fields)
  values ((select auth.uid()), 'update',
          case when kind = 'link' then 'website_links' else 'website_words' end,
          item::text, array['removed_at']);
  return 'removed';
end;
$$;

create function private.website_set_platform(address text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not (select private.is_admin()) then
    raise exception 'Only an admin changes the website' using errcode = '42501';
  end if;
  update public.website_settings
  set posting_platform = nullif(trim(coalesce(address, '')), ''),
      changed_by = (select auth.uid()), changed_at = now()
  where id;
  insert into public.activity_log (actor_id, action, table_name, record_id, changed_fields)
  values ((select auth.uid()), 'update', 'website_settings', 'posting_platform',
          array['posting_platform']);
  return 'saved';
end;
$$;

revoke execute on function private.website_add_link(text, text, text, boolean) from public, anon;
revoke execute on function private.website_add_words(text, text, boolean) from public, anon;
revoke execute on function private.website_remove(text, bigint) from public, anon;
revoke execute on function private.website_set_platform(text) from public, anon;
grant execute on function private.website_add_link(text, text, text, boolean) to authenticated;
grant execute on function private.website_add_words(text, text, boolean) to authenticated;
grant execute on function private.website_remove(text, bigint) to authenticated;
grant execute on function private.website_set_platform(text) to authenticated;

create function public.website_add_link(section text, link text, title text, permission boolean)
returns bigint language sql security invoker set search_path = ''
as $$ select private.website_add_link(section, link, title, permission) $$;
create function public.website_add_words(shown_name text, words text, permission boolean)
returns bigint language sql security invoker set search_path = ''
as $$ select private.website_add_words(shown_name, words, permission) $$;
create function public.website_remove(kind text, item bigint)
returns text language sql security invoker set search_path = ''
as $$ select private.website_remove(kind, item) $$;
create function public.website_set_platform(address text)
returns text language sql security invoker set search_path = ''
as $$ select private.website_set_platform(address) $$;

revoke execute on function public.website_add_link(text, text, text, boolean) from public, anon;
revoke execute on function public.website_add_words(text, text, boolean) from public, anon;
revoke execute on function public.website_remove(text, bigint) from public, anon;
revoke execute on function public.website_set_platform(text) from public, anon;
grant execute on function public.website_add_link(text, text, text, boolean) to authenticated;
grant execute on function public.website_add_words(text, text, boolean) to authenticated;
grant execute on function public.website_remove(text, bigint) to authenticated;
grant execute on function public.website_set_platform(text) to authenticated;


-- ===== 5. What the website may show (the only door open to the public) =====
-- The same shape as the website's content/testimonials.json, plus "life".
create function private.website_content()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'videos', coalesce((select jsonb_agg(jsonb_build_object('link', l.link, 'title', l.title)
                                         order by l.added_at desc)
                        from public.website_links l
                        where l.section = 'testimonials' and l.removed_at is null), '[]'::jsonb),
    'life', coalesce((select jsonb_agg(jsonb_build_object('link', l.link, 'title', l.title)
                                       order by l.added_at desc)
                      from public.website_links l
                      where l.section = 'life' and l.removed_at is null), '[]'::jsonb),
    'words', coalesce((select jsonb_agg(jsonb_build_object('name', w.shown_name, 'words', w.words)
                                        order by w.added_at desc)
                       from public.website_words w
                       where w.removed_at is null), '[]'::jsonb)
  )
$$;
-- As with the messenger doors (20261214062417): the public door runs as its
-- owner, because anon cannot reach the private schema; the private function
-- is closed to everybody else.
revoke execute on function private.website_content() from public, anon, authenticated;

create function public.website_content()
returns jsonb language sql stable security definer set search_path = ''
as $$ select private.website_content() $$;
revoke execute on function public.website_content() from public;
grant execute on function public.website_content() to anon, authenticated;


-- ===== 6. Consent to be filmed for social media, on the patient's record =====
-- The same rules as operation_consents (20261109170525).
create table public.media_consents (
  id               bigint generated always as identity primary key,
  patient_id       bigint not null references public.patients (id),
  -- The tick stands for the signature, as on the operation consent.
  consent_ticked   boolean not null check (consent_ticked),
  consented_on     date not null check (consented_on <= current_date),
  recorded_by      uuid not null default auth.uid() references public.staff (id),
  created_at       timestamptz not null default now(),
  voided_at        timestamptz,
  voided_by        uuid references public.staff (id),
  void_reason      text,
  constraint media_consents_void_needs_reason
    check (voided_at is null or coalesce(length(trim(void_reason)), 0) > 0)
);
create index media_consents_patient_idx on public.media_consents (patient_id);

revoke all on public.media_consents from anon, authenticated;
alter table public.media_consents enable row level security;
grant select, insert on public.media_consents to authenticated;
grant update (voided_at, voided_by, void_reason) on public.media_consents to authenticated;

create policy media_consents_read on public.media_consents for select to authenticated
  using (private.can_use_record(patient_id));
create policy media_consents_insert on public.media_consents for insert to authenticated
  with check (private.can_use_record(patient_id) and recorded_by = (select auth.uid()));
create policy media_consents_update on public.media_consents for update to authenticated
  using (private.can_use_record(patient_id))
  with check (private.can_use_record(patient_id) and voided_by = (select auth.uid()));

create trigger media_consents_activity after insert or update on public.media_consents
  for each row execute function private.write_activity();
create trigger media_consents_refuse_double before insert on public.media_consents
  for each row execute function private.refuse_double('recorded_by', 'created_at');
create trigger media_consents_guard_void before insert or update on public.media_consents
  for each row execute function private.guard_void_and_time();
