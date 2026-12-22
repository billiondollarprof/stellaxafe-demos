-- =============================================================================
-- 20261218170520_birthday_email.sql
--
-- What this is: the birthday email. Each patient who has an email on file gets
-- a birthday card by email on their birthday, as well as the birthday SMS that
-- already goes. At most 50 birthday emails go in one Lagos day. On a busy day
-- antenatal mothers and babies born in the hospital go first. The extra people
-- get the SMS only, and nothing carries over to the next day.
--
-- Why: Anthony, 2026-12-18 (request 352): birthday on WhatsApp would be a
-- marketing message and cost too much, so it stays SMS. "If we want to still
-- be sending card design, then let's use the email... sending email with a card
-- design is easier." The Resend free tier is 100 emails a day, so "we can cap
-- number of email messages sent as a birthday wish, 50 per day... you always
-- prioritize antenatal babies born in the hospital first". The email is the one
-- the patient gave at registration, with a line at the bottom to tell the front
-- desk to stop it. "Above 50... Just cap it 50. Next day is the people for that
-- day." For an antenatal patient it is the mother's email, because she is the
-- patient. A baby's file has no email of its own, so the mother's goes.
--
-- Rules:
--   - Nobody reads or writes birthday_emails directly. Only the Worker, by the
--     shared secret it already holds for the other messages.
--   - One email for each patient and birthday (a double tap, or two Workers at
--     once, cannot send twice). A row the Worker took and never answered is
--     given up after a day, never sent again.
--   - The cap counts every row made for the Lagos day: 50 in all.
--   - A phone that was stopped (the front desk or the admin stopped the
--     patient's messages) gets no email either.
--   - No email address, name or words are kept here: only the patient number,
--     the day and the state. The address is read from the patient at the
--     moment of sending and never written to a log.
--
-- Also in this change (Anthony's yes, 2026-12-18):
--   - The birthday SMS is no longer sent on the day a baby is born: the
--     birthday must be after the birth date (section 7).
--   - The vaccine reminder's first message asks Meta for the template
--     rhema_vaccine_tomorrow_first_b, because the first one was submitted in
--     "English (IRL)" and Meta does not let a name or language change, nor a
--     deleted name be used again (section 8).
--
-- Never: send an email to an address typed in a request; send more than 50
-- birthday emails for one Lagos day; send twice for one birthday.
-- =============================================================================


-- ===== 1. The table =====
-- state: waiting, sending, sent, failed, cancelled (stopped, or the kind was
-- switched off, or the patient has no email any more).
-- priority: 1 for an antenatal mother or a baby born in the hospital, else 2.

create table public.birthday_emails (
  id           bigint generated always as identity primary key,
  patient_id   bigint not null references public.patients (id),
  about_on     date not null,
  send_on      date not null,
  priority     smallint not null check (priority in (1, 2)),
  status       text not null default 'waiting'
               check (status in ('waiting', 'sending', 'sent', 'failed', 'cancelled')),
  error_code   text check (length(error_code) <= 200),
  created_at   timestamptz not null default now(),
  claimed_at   timestamptz,
  finished_at  timestamptz,
  unique (patient_id, about_on)
);

create index birthday_emails_day_idx on public.birthday_emails (send_on, status, priority, id);

-- Supabase gives every new table full rights. Take them all away. Nobody
-- reads this table from the app: only the security definer doors below touch it.
revoke all on public.birthday_emails from anon, authenticated;
alter table public.birthday_emails enable row level security;

create policy no_direct_use on public.birthday_emails
  for all to anon, authenticated using (false) with check (false);


-- ===== 2. The daily cap =====
-- One place for the number, so a change is one line here.

create function private.birthday_email_cap()
returns integer
language sql
immutable
set search_path = ''
as $$ select 50; $$;


-- ===== 3. Fill today's list =====
-- Adds today's birthday emails up to the cap, antenatal mothers and babies
-- born in the hospital first. A 29 February birthday is wished on 28 February
-- in other years, as for the SMS. A baby born today is not wished a happy
-- birthday: the birthday must be after the birth date.

create function private.messenger_birthday_emails_today(secret text)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  today date := private.lagos_today();
  room  integer;
  added integer;
begin
  if not private.is_messenger(secret) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;

  -- A row taken more than a day ago and never answered is given up.
  update public.birthday_emails
  set status = 'failed', error_code = 'no answer from the sender', finished_at = now()
  where status = 'sending' and claimed_at < now() - interval '1 day';

  select greatest(private.birthday_email_cap() - count(*), 0) into room
  from public.birthday_emails where send_on = today;

  if room = 0 then
    return 0;
  end if;

  -- Everyone with a birthday today and an address, then the first ones up to
  -- the room left: priority 1 (antenatal mothers, babies born here) first.
  with candidates as (
    select pt.id,
           case when exists (select 1 from public.pregnancies g where g.mother_id = pt.id)
                  or exists (select 1 from public.births b where b.baby_id = pt.id)
                then 1 else 2 end as priority
    from public.patients pt
    join public.message_kinds k on k.key = 'birthday' and k.switched_on
    where pt.voided_at is null
      and pt.date_of_birth is not null
      and pt.date_of_birth < today
      and (
        (extract(month from pt.date_of_birth), extract(day from pt.date_of_birth))
          = (extract(month from today), extract(day from today))
        or (extract(month from pt.date_of_birth) = 2 and extract(day from pt.date_of_birth) = 29
            and extract(month from today) = 2 and extract(day from today) = 28
            and extract(day from (make_date(extract(year from today)::int, 3, 1) - 1)) = 28)
      )
      and not (pt.phone is not null and private.phone_stopped(pt.phone))
      and coalesce(
            nullif(trim(pt.email), ''),
            (select nullif(trim(m.email), '')
               from public.births b join public.patients m on m.id = b.mother_id
              where b.baby_id = pt.id limit 1)
          ) like '%_@_%'
  )
  insert into public.birthday_emails (patient_id, about_on, send_on, priority)
  select c.id, today, today, c.priority
  from candidates c
  order by c.priority, c.id
  limit room
  on conflict (patient_id, about_on) do nothing;

  get diagnostics added = row_count;
  return added;
end;
$$;


-- ===== 4. The Worker takes the next email to send =====
-- One waiting row of today, under a lock (two Workers cannot take the same
-- one), marked sending. A patient stopped or voided since, or with no email
-- any more, is cancelled instead. Answers null when nothing is waiting.
-- The address is the patient's own, or the mother's for a baby.

create function private.messenger_birthday_email_claim(secret text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  row_now public.birthday_emails;
  pt      public.patients;
  address text;
  is_baby boolean;
begin
  if not private.is_messenger(secret) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;

  loop
    select * into row_now from public.birthday_emails
    where status = 'waiting' and send_on = private.lagos_today()
    order by priority, id
    limit 1
    for update skip locked;

    if row_now.id is null then
      return null;
    end if;

    select * into pt from public.patients where id = row_now.patient_id;
    is_baby := exists (select 1 from public.births b where b.baby_id = pt.id);

    address := coalesce(
      nullif(trim(pt.email), ''),
      (select nullif(trim(m.email), '')
         from public.births b join public.patients m on m.id = b.mother_id
        where b.baby_id = pt.id limit 1)
    );

    if pt.voided_at is not null
       or not exists (select 1 from public.message_kinds k where k.key = 'birthday' and k.switched_on)
       or (pt.phone is not null and private.phone_stopped(pt.phone))
       or address is null or address not like '%_@_%' then
      update public.birthday_emails set status = 'cancelled', finished_at = now() where id = row_now.id;
      continue;
    end if;

    update public.birthday_emails set status = 'sending', claimed_at = now() where id = row_now.id;

    return jsonb_build_object(
      'id', row_now.id,
      'to', address,
      'name', split_part(trim(pt.full_name), ' ', 1),
      'for_baby', is_baby
    );
  end loop;
end;
$$;


-- ===== 5. The Worker says how it went =====

create function private.messenger_birthday_email_done(secret text, email_id bigint, sent boolean, p_error text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not private.is_messenger(secret) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;

  update public.birthday_emails
  set status = case when sent then 'sent' else 'failed' end,
      error_code = case when sent then null else left(coalesce(p_error, 'failed'), 200) end,
      finished_at = now()
  where id = email_id and status = 'sending';
end;
$$;


-- ===== 6. The doors the Worker calls =====
-- Same pattern as the other messenger doors (20261214083918): the real door
-- lives in the hidden messenger_door schema that only anon (the Worker signs
-- in as nobody) may use; the public one only passes the call on, with the
-- caller's rights. Each refuses without the shared secret.

revoke execute on function private.birthday_email_cap()                                   from public, anon, authenticated;
revoke execute on function private.messenger_birthday_emails_today(text)                  from public, anon, authenticated;
revoke execute on function private.messenger_birthday_email_claim(text)                   from public, anon, authenticated;
revoke execute on function private.messenger_birthday_email_done(text, bigint, boolean, text) from public, anon, authenticated;

create function messenger_door.birthday_emails_today(secret text)
returns integer language sql security definer set search_path = ''
as $$ select private.messenger_birthday_emails_today(secret); $$;

create function messenger_door.birthday_email_claim(secret text)
returns jsonb language sql security definer set search_path = ''
as $$ select private.messenger_birthday_email_claim(secret); $$;

create function messenger_door.birthday_email_done(secret text, email_id bigint, sent boolean, error text)
returns void language sql security definer set search_path = ''
as $$ select private.messenger_birthday_email_done(secret, email_id, sent, error); $$;

revoke execute on function messenger_door.birthday_emails_today(text)                      from public, authenticated;
revoke execute on function messenger_door.birthday_email_claim(text)                       from public, authenticated;
revoke execute on function messenger_door.birthday_email_done(text, bigint, boolean, text) from public, authenticated;
grant  execute on function messenger_door.birthday_emails_today(text)                      to anon;
grant  execute on function messenger_door.birthday_email_claim(text)                       to anon;
grant  execute on function messenger_door.birthday_email_done(text, bigint, boolean, text) to anon;

create function public.messenger_birthday_emails_today(secret text)
returns integer language sql security invoker set search_path = ''
as $$ select messenger_door.birthday_emails_today(secret); $$;

create function public.messenger_birthday_email_claim(secret text)
returns jsonb language sql security invoker set search_path = ''
as $$ select messenger_door.birthday_email_claim(secret); $$;

create function public.messenger_birthday_email_done(secret text, email_id bigint, sent boolean, error text default null)
returns void language sql security invoker set search_path = ''
as $$ select messenger_door.birthday_email_done(secret, email_id, sent, error); $$;

revoke execute on function public.messenger_birthday_emails_today(text)                      from public, authenticated;
revoke execute on function public.messenger_birthday_email_claim(text)                       from public, authenticated;
revoke execute on function public.messenger_birthday_email_done(text, bigint, boolean, text) from public, authenticated;
grant  execute on function public.messenger_birthday_emails_today(text)                      to anon;
grant  execute on function public.messenger_birthday_email_claim(text)                       to anon;
grant  execute on function public.messenger_birthday_email_done(text, bigint, boolean, text) to anon;


-- ===== 7. The birthday SMS: never on the day of birth =====
-- The same function as in 20261215013615_births_and_vaccines.sql, with one
-- change: the birthday line needs the birth date to be before the day.

create or replace function private.messages_due(day date)
returns table (patient_id bigint, kind text, about_on date)
language sql
stable
security definer
set search_path = ''
as $$
  with antenatal as (
    select distinct on (v.patient_id) v.patient_id, v.return_on, v.visit_on as set_on
    from public.antenatal_visits v
    where v.voided_at is null and v.return_on is not null
    order by v.patient_id, v.visit_on desc, v.id desc
  ),
  appointment as (
    select distinct on (n.patient_id) n.patient_id, n.come_back_on as return_on,
           (n.created_at at time zone 'Africa/Lagos')::date as set_on
    from public.consultation_notes n
    where n.voided_at is null and n.come_back_on is not null
    order by n.patient_id, n.created_at desc, n.id desc
  ),
  -- Each visit not given yet, for babies whose vaccines have started here.
  vaccine_due as (
    select b.id as patient_id, b.date_of_birth + v.age_days as due_on
    from public.patients b
    cross join public.vaccine_visits v
    where v.age_days > 0
      and exists (select 1 from public.vaccinations g where g.baby_id = b.id and g.voided_at is null)
      and not exists (select 1 from public.vaccinations g
                      where g.baby_id = b.id and g.visit_key = v.key and g.voided_at is null)
  ),
  due as (
    select a.patient_id, 'antenatal_tomorrow' as kind, a.return_on as about_on from antenatal a
      where a.return_on - a.set_on >= 7 and a.return_on - 1 = day
    union all
    select a.patient_id, 'antenatal_today', a.return_on from antenatal a
      where a.return_on - a.set_on < 7 and a.return_on = day
    union all
    select p.patient_id, 'appointment_tomorrow', p.return_on from appointment p
      where p.return_on - p.set_on >= 7 and p.return_on - 1 = day
    union all
    select p.patient_id, 'appointment_today', p.return_on from appointment p
      where p.return_on - p.set_on < 7 and p.return_on = day
    union all
    -- A 29 February birthday is wished on 28 February in other years.
    -- Never on the day of birth itself (Anthony, 2026-12-18).
    select pt.id, 'birthday', day from public.patients pt
      where pt.date_of_birth < day
        and ((extract(month from pt.date_of_birth), extract(day from pt.date_of_birth))
               = (extract(month from day), extract(day from day))
             or (extract(month from pt.date_of_birth) = 2 and extract(day from pt.date_of_birth) = 29
                 and extract(month from day) = 2 and extract(day from day) = 28
                 and extract(day from (make_date(extract(year from day)::int, 3, 1) - 1)) = 28))
    union all
    select s.patient_id, 'check_in', (s.discharged_at at time zone 'Africa/Lagos')::date
      from public.admissions s
      where s.discharged_at is not null
        and (s.discharged_at at time zone 'Africa/Lagos')::date = day - 3
    union all
    select d.patient_id, 'vaccine_tomorrow', d.due_on from vaccine_due d
      where d.due_on - 1 = day
    union all
    select d.patient_id, 'vaccine_missed', d.due_on from vaccine_due d
      where d.due_on + 7 = day
    union all
    select r.patient_id, 'lab_ready', day from public.lab_requests r
      where r.status = 'completed'
        and (r.completed_at at time zone 'Africa/Lagos')::date = day
        and (r.requested_at at time zone 'Africa/Lagos')::date < day
        and not exists (select 1 from public.admissions s
                        where s.patient_id = r.patient_id and s.discharged_at is null)
  )
  select distinct d.patient_id, d.kind, d.about_on
  from due d
  join public.patients pt on pt.id = d.patient_id
  join public.message_kinds k on k.key = d.kind
  where pt.voided_at is null
    and pt.phone is not null
    and k.switched_on
    and not private.phone_stopped(pt.phone);
$$;


-- ===== 8. The vaccine reminder's first message: the corrected template =====

update public.message_kinds
set wa_template_first = 'rhema_vaccine_tomorrow_first_b'
where key = 'vaccine_tomorrow' and wa_template_first = 'rhema_vaccine_tomorrow_first';

