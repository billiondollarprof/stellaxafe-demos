-- =============================================================================
-- 20261214062417_messaging.sql
--
-- What this is: messages to patients (requests 312, 315, 316, 317).
-- Reminders, birthday wishes and the 3 day check-in go on WhatsApp, and by
-- SMS when WhatsApp says the message failed. Patients answer with quick
-- reply buttons, can stop the messages at any time, and their messages
-- land in a Messages place in Automations, where the admin reads and
-- answers them.
--
-- Why: Anthony, 2026-12-14: "once it fails, let's go to SMS in seconds...
-- There's nothing like a retry. Idempotency... and double this thing is
-- checked for... each time they receive a message, there will be a opt-out
-- button... If they don't like it, they put thumbs down. Then the system...
-- ask them if they want to opt out or remain with a quick reply... Every
-- antenatal return gets a reminder. But for the ones that extend their
-- return up to 7 days, gets that 24 hours before. And they don't get [the
-- morning] reminder anymore... front desk should be able to switch it
-- off. Admin should also be able to switch it off for them... when
-- somebody sends a message on WhatsApp, they'll read it inside the app."
--
-- Rules:
--   - Reminders (antenatal and every other appointment): one per
--     appointment. Set 7 or more calendar days ahead: the day before.
--     Otherwise: the morning of the day. Never both.
--   - One message per patient, kind and appointment (or birthday, or
--     discharge), enforced by a unique key. A row is claimed under a lock
--     before it is sent, and its status only moves forward.
--   - WhatsApp failed: the same message goes by SMS, once. SMS failed:
--     "not reached". Nothing is ever sent again.
--   - A stop is kept by phone number, so a family sharing one phone is
--     stopped together. The patient (Stop button, or STOP by SMS), the
--     front desk or the admin can stop; the front desk or the admin can
--     start again when the patient asks.
--   - The Worker reaches the messaging functions with the shared secret it
--     already holds for alerts (rhema_push_secret in Vault). That secret
--     opens these functions only, never a table.
--   - Only the admin reads the queue and the patients' messages; reading a
--     conversation is logged by its phone's patient, never its words.
--   - Every kind starts switched off. The admin switches each on once its
--     WhatsApp template is approved.
--
-- Never: store a diagnosis, a test or a drug in a message; send a message
-- twice; send to a stopped phone; let anybody but the admin read what a
-- patient wrote; put a phone or a name in the activity log.
-- =============================================================================


-- ===== 1. The doctor's "Come back on" =======================================
-- Set on the consultation note. A note is never edited, so a new date
-- comes with a new note. It must be after the day the note is written and
-- within a year (checked by the trigger, in Lagos time).

alter table public.consultation_notes add column come_back_on date;

create function private.check_come_back_on()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  written_on date := (coalesce(new.created_at, now()) at time zone 'Africa/Lagos')::date;
begin
  if new.come_back_on is not null
     and (new.come_back_on <= written_on or new.come_back_on > written_on + 366) then
    raise exception 'Come back on must be after today and within a year' using errcode = '23514';
  end if;
  return new;
end;
$$;

revoke execute on function private.check_come_back_on() from public, anon, authenticated;

create trigger consultation_notes_come_back_on
  before insert or update of come_back_on on public.consultation_notes
  for each row execute function private.check_come_back_on();


-- ===== 2. The kinds of message ==============================================
-- One row per kind. channel: how it goes first (whatsapp, then SMS if it
-- fails; or sms only, for a message Meta would charge as marketing).
-- wa_template_first: the template for a patient's first ever message, with
-- the line "No adverts" (Anthony's design); empty means use wa_template.
-- The SMS words take {name} and {date}.

create table public.message_kinds (
  key                text primary key,
  title              text not null,
  sort               smallint not null,
  channel            text not null check (channel in ('whatsapp', 'sms')),
  switched_on        boolean not null default false,
  wa_template        text not null,
  wa_template_first  text,
  sms_text           text not null check (length(sms_text) <= 300),
  changed_by         uuid references public.staff (id),
  changed_at         timestamptz
);

revoke all on public.message_kinds from anon, authenticated;
alter table public.message_kinds enable row level security;
grant select on public.message_kinds to authenticated;

create policy message_kinds_read on public.message_kinds
  for select to authenticated
  using ((select private.is_active_staff()));

insert into public.message_kinds (key, title, sort, channel, wa_template, wa_template_first, sms_text) values
  ('antenatal_tomorrow', 'Antenatal visit, the day before', 1, 'whatsapp',
   'rhema_antenatal_tomorrow', 'rhema_antenatal_tomorrow_first',
   'RHEMA Medical Center: Dear {name}, your antenatal visit is tomorrow, {date}. We look forward to seeing you.'),
  ('antenatal_today', 'Antenatal visit, the morning of the day', 2, 'whatsapp',
   'rhema_antenatal_today', 'rhema_antenatal_today_first',
   'RHEMA Medical Center: Good morning {name}, your antenatal visit is today. We look forward to seeing you.'),
  ('appointment_tomorrow', 'Appointment, the day before', 3, 'whatsapp',
   'rhema_appointment_tomorrow', 'rhema_appointment_tomorrow_first',
   'RHEMA Medical Center: Dear {name}, your appointment with the doctor is tomorrow, {date}. We look forward to seeing you.'),
  ('appointment_today', 'Appointment, the morning of the day', 4, 'whatsapp',
   'rhema_appointment_today', 'rhema_appointment_today_first',
   'RHEMA Medical Center: Good morning {name}, your appointment with the doctor is today. We look forward to seeing you.'),
  ('check_in', 'Check-up, 3 days after discharge', 5, 'whatsapp',
   'rhema_check_in', 'rhema_check_in_first',
   'RHEMA Medical Center: Dear {name}, we are checking on you after your discharge. Please take your medicines as prescribed. If anything worries you, call the hospital.'),
  ('birthday', 'Birthday wishes', 6, 'sms',
   'rhema_birthday', 'rhema_birthday_first',
   'RHEMA Medical Center wishes you a happy birthday, {name}. We wish you good health all year.');


-- ===== 3. Stopped phones ====================================================
-- One row per phone that was ever stopped. stopped false: started again.

create table public.message_stops (
  phone       text primary key check (phone ~ '^0[0-9]{10}$'),
  stopped     boolean not null,
  how         text not null check (how in ('whatsapp', 'sms', 'front_desk', 'admin')),
  changed_by  uuid references public.staff (id),
  changed_at  timestamptz not null default now()
);

revoke all on public.message_stops from anon, authenticated;
alter table public.message_stops enable row level security;
create index message_stops_changed_by_idx on public.message_stops (changed_by);


-- ===== 4. The queue: one row per message ====================================
-- status, in order: waiting, sending, sent, delivered, read (WhatsApp);
-- sms_sending, sms_sent, sms_delivered (after a WhatsApp failure, or for an
-- SMS-only kind); not_reached (SMS failed); cancelled (stopped or switched
-- off before sending). No message words are kept, only the kind.

create table public.message_queue (
  id             bigint generated always as identity primary key,
  patient_id     bigint not null references public.patients (id),
  kind           text not null references public.message_kinds (key),
  -- The appointment day, the birthday, or the discharge day.
  about_on       date not null,
  send_on        date not null,
  first_message  boolean not null default false,
  status         text not null default 'waiting' check (status in (
                   'waiting', 'sending', 'sent', 'delivered', 'read',
                   'sms_sending', 'sms_sent', 'sms_delivered', 'not_reached', 'cancelled')),
  wa_id          text unique,
  sms_id         text unique,
  error_code     text check (length(error_code) <= 200),
  created_at     timestamptz not null default now(),
  claimed_at     timestamptz,
  sent_at        timestamptz,
  delivered_at   timestamptz,
  read_at        timestamptz,
  failed_at      timestamptz,
  sms_sent_at    timestamptz,
  finished_at    timestamptz,
  unique (patient_id, kind, about_on)
);

create index message_queue_send_idx on public.message_queue (send_on, status);
create index message_queue_kind_idx on public.message_queue (kind);

revoke all on public.message_queue from anon, authenticated;
alter table public.message_queue enable row level security;


-- ===== 5. The conversation with patients ====================================
-- What patients send (text, or a quick reply button) and what goes back
-- (the admin's answer, or the automatic answer to a thumbs down).

create table public.patient_messages (
  id           bigint generated always as identity primary key,
  phone        text not null check (phone ~ '^0[0-9]{10}$'),
  -- The patient, when exactly one patient has this phone.
  patient_id   bigint references public.patients (id),
  direction    text not null check (direction in ('in', 'out')),
  channel      text not null check (channel in ('whatsapp', 'sms')),
  body         text check (length(body) <= 4096),
  button       text check (button in ('like', 'dislike', 'stop', 'keep')),
  -- The message it answers, for a quick reply.
  queue_id     bigint references public.message_queue (id),
  provider_id  text unique,
  -- Outgoing only: waiting, sent, delivered, read, failed.
  status       text check (status in ('waiting', 'sent', 'delivered', 'read', 'failed')),
  sent_by      uuid references public.staff (id),
  created_at   timestamptz not null default now(),
  read_at      timestamptz,
  read_by      uuid references public.staff (id),
  check (body is not null or button is not null)
);

create index patient_messages_phone_idx   on public.patient_messages (phone, created_at desc);
create index patient_messages_patient_idx on public.patient_messages (patient_id);
create index patient_messages_queue_idx   on public.patient_messages (queue_id);
create index patient_messages_sent_by_idx on public.patient_messages (sent_by);
create index patient_messages_read_by_idx on public.patient_messages (read_by);

revoke all on public.patient_messages from anon, authenticated;
alter table public.patient_messages enable row level security;


-- ===== 6. Small helpers =====================================================

-- Today in Lagos.
create function private.lagos_today()
returns date
language sql
stable
set search_path = ''
as $$ select (now() at time zone 'Africa/Lagos')::date; $$;

-- Is this the Worker? It must show the shared secret saved in Vault.
create function private.is_messenger(given text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select given is not null and length(given) >= 16 and exists (
    select 1 from vault.decrypted_secrets
    where name = 'rhema_push_secret' and decrypted_secret = given
  );
$$;

-- 08035550126 -> 2348035550126 (what WhatsApp and the SMS company want).
create function private.phone_international(phone text)
returns text
language sql
immutable
set search_path = ''
as $$ select case when phone ~ '^0[0-9]{10}$' then '234' || substr(phone, 2) end; $$;

-- 2348035550126 (or +234...) -> 08035550126.
create function private.phone_local(given text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case
    when regexp_replace(given, '[^0-9]', '', 'g') ~ '^234[0-9]{10}$'
      then '0' || substr(regexp_replace(given, '[^0-9]', '', 'g'), 4)
    when regexp_replace(given, '[^0-9]', '', 'g') ~ '^0[0-9]{10}$'
      then regexp_replace(given, '[^0-9]', '', 'g')
  end;
$$;

-- Is this phone stopped?
create function private.phone_stopped(given text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$ select coalesce((select stopped from public.message_stops where phone = given), false); $$;

-- The one patient with this phone, or null when none or several.
create function private.patient_of_phone(given text)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
  select case when count(*) = 1 then min(id) end
  from public.patients where phone = given and voided_at is null;
$$;

-- A status's place in the order, so a status only moves forward.
create function private.message_step(status text)
returns smallint
language sql
immutable
set search_path = ''
as $$
  select case status
    when 'waiting' then 0 when 'sending' then 1 when 'sent' then 2
    when 'delivered' then 3 when 'read' then 4 when 'sms_sending' then 5
    when 'sms_sent' then 6 when 'sms_delivered' then 7
    when 'not_reached' then 8 when 'cancelled' then 9
  end::smallint;
$$;

revoke execute on function private.lagos_today()               from public, anon, authenticated;
revoke execute on function private.is_messenger(text)          from public, anon, authenticated;
revoke execute on function private.phone_international(text)   from public, anon, authenticated;
revoke execute on function private.phone_local(text)           from public, anon, authenticated;
revoke execute on function private.phone_stopped(text)         from public, anon, authenticated;
revoke execute on function private.patient_of_phone(text)      from public, anon, authenticated;
revoke execute on function private.message_step(text)          from public, anon, authenticated;


-- ===== 7. Who is due today ==================================================
-- The reminder rule: set 7 or more days ahead, the day before; otherwise
-- the morning of the day. Only the newest return date of each patient
-- counts, so a changed date replaces the old one.

create function private.messages_due(day date)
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
    select pt.id, 'birthday', day from public.patients pt
      where (extract(month from pt.date_of_birth), extract(day from pt.date_of_birth))
            = (extract(month from day), extract(day from day))
         or (extract(month from pt.date_of_birth) = 2 and extract(day from pt.date_of_birth) = 29
             and extract(month from day) = 2 and extract(day from day) = 28
             and extract(day from (make_date(extract(year from day)::int, 3, 1) - 1)) = 28)
    union all
    select s.patient_id, 'check_in', (s.discharged_at at time zone 'Africa/Lagos')::date
      from public.admissions s
      where s.discharged_at is not null
        and (s.discharged_at at time zone 'Africa/Lagos')::date = day - 3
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

revoke execute on function private.messages_due(date) from public, anon, authenticated;


-- ===== 8. The Worker: fill today's queue ====================================
-- Run every morning. Running it twice adds nothing the second time.
-- Answers how many new rows it added.

create function private.messenger_queue_today(secret text)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  added integer;
begin
  if not private.is_messenger(secret) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;

  -- A row claimed more than a day ago and never answered is given up, so
  -- it is never sent again.
  update public.message_queue
  set status = 'not_reached', error_code = 'no answer from the sender', finished_at = now()
  where status in ('sending', 'sms_sending') and claimed_at < now() - interval '1 day';

  insert into public.message_queue (patient_id, kind, about_on, send_on, first_message)
  select d.patient_id, d.kind, d.about_on, private.lagos_today(),
         not exists (
           select 1 from public.message_queue q
           join public.patients other on other.id = q.patient_id
           where other.phone = pt.phone
             and q.status in ('sent', 'delivered', 'read', 'sms_sent', 'sms_delivered')
         )
  from private.messages_due(private.lagos_today()) d
  join public.patients pt on pt.id = d.patient_id
  on conflict (patient_id, kind, about_on) do nothing;

  get diagnostics added = row_count;
  return added;
end;
$$;


-- ===== 9. The Worker: take the next message to send =========================
-- Takes one waiting row of today under a lock (two Workers at once cannot
-- take the same row), marks it sending, and gives what the message needs.
-- A row whose phone was stopped, or whose kind was switched off, since it
-- was queued is cancelled instead. Answers null when nothing is waiting.

create function private.messenger_claim(secret text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  row_now public.message_queue;
  pt      public.patients;
  k       public.message_kinds;
begin
  if not private.is_messenger(secret) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;

  loop
    select * into row_now from public.message_queue
    where status = 'waiting' and send_on = private.lagos_today()
    order by id
    limit 1
    for update skip locked;

    if row_now.id is null then
      return null;
    end if;

    select * into pt from public.patients where id = row_now.patient_id;
    select * into k  from public.message_kinds where key = row_now.kind;

    if pt.voided_at is not null or pt.phone is null or not k.switched_on
       or private.phone_stopped(pt.phone) then
      update public.message_queue set status = 'cancelled', finished_at = now() where id = row_now.id;
      continue;
    end if;

    update public.message_queue
    set status = case when k.channel = 'sms' then 'sms_sending' else 'sending' end,
        claimed_at = now()
    where id = row_now.id;

    return jsonb_build_object(
      'id', row_now.id,
      'channel', k.channel,
      'to', private.phone_international(pt.phone),
      'name', split_part(trim(pt.full_name), ' ', 1),
      'about_on', row_now.about_on,
      'kind', k.key,
      'template', case when row_now.first_message then coalesce(k.wa_template_first, k.wa_template) else k.wa_template end,
      'sms_text', k.sms_text,
      'first_message', row_now.first_message
    );
  end loop;
end;
$$;


-- ===== 10. News that came before we knew the message number ================
-- WhatsApp can report on a message a moment before the Worker has saved the
-- number WhatsApp gave it. That news waits here, and is used the moment
-- the number is saved, so a "failed" is never lost.

create table public.message_early_news (
  provider_id  text not null,
  news         text not null check (news in ('sent', 'delivered', 'read', 'failed')),
  error_code   text check (length(error_code) <= 200),
  received_at  timestamptz not null default now(),
  primary key (provider_id, news)
);

revoke all on public.message_early_news from anon, authenticated;
alter table public.message_early_news enable row level security;


-- ===== 11. The Worker: what the sender said ================================
-- After the call to WhatsApp or the SMS company. accepted: it took the
-- message and gave its number. Refused: a WhatsApp refusal turns into an SMS
-- once (the answer carries what the SMS needs); an SMS refusal is the end.

-- WhatsApp failed: the same message goes by SMS, once. The caller holds the
-- row's lock. Answers what the SMS needs, or that the phone is stopped.
create function private.message_to_sms(queue_id bigint, p_error text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  row_now public.message_queue;
  pt      public.patients;
  k       public.message_kinds;
begin
  select * into row_now from public.message_queue q where q.id = queue_id;
  select * into pt from public.patients p where p.id = row_now.patient_id;
  select * into k  from public.message_kinds mk where mk.key = row_now.kind;

  if pt.phone is null or private.phone_stopped(pt.phone) then
    update public.message_queue q
    set status = 'cancelled', error_code = left(p_error, 200), failed_at = now(), finished_at = now()
    where q.id = queue_id;
    return jsonb_build_object('result', 'cancelled');
  end if;

  update public.message_queue q
  set status = 'sms_sending', error_code = left(p_error, 200), failed_at = now(), claimed_at = now()
  where q.id = queue_id;

  return jsonb_build_object(
    'result', 'send_sms',
    'id', queue_id,
    'to', private.phone_international(pt.phone),
    'name', split_part(trim(pt.full_name), ' ', 1),
    'about_on', row_now.about_on,
    'kind', k.key,
    'sms_text', k.sms_text,
    'first_message', row_now.first_message
  );
end;
$$;

revoke execute on function private.message_to_sms(bigint, text) from public, anon, authenticated;

-- Move a WhatsApp message forward to delivered or read. Never back.
create function private.message_forward(queue_id bigint, p_news text)
returns void
language sql
security definer
set search_path = ''
as $$
  update public.message_queue q
  set status = p_news,
      delivered_at = coalesce(q.delivered_at, now()),
      read_at = case when p_news = 'read' then now() else q.read_at end,
      finished_at = coalesce(q.finished_at, now())
  where q.id = queue_id
    and p_news in ('delivered', 'read')
    and q.status in ('sending', 'sent', 'delivered')
    and private.message_step(p_news) > private.message_step(q.status);
$$;

revoke execute on function private.message_forward(bigint, text) from public, anon, authenticated;

create function private.messenger_sent(secret text, queue_id bigint, accepted boolean,
                                       p_provider_id text, p_error text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  row_now public.message_queue;
  best    text;
begin
  if not private.is_messenger(secret) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;

  select * into row_now from public.message_queue q where q.id = queue_id for update;
  if row_now.id is null then
    return jsonb_build_object('result', 'unknown');
  end if;

  if row_now.status = 'sending' then
    if not accepted or p_provider_id is null then
      return private.message_to_sms(queue_id, coalesce(p_error, 'refused'));
    end if;
    update public.message_queue q set status = 'sent', wa_id = p_provider_id, sent_at = now() where q.id = queue_id;

    -- News that came early for this number.
    if exists (select 1 from public.message_early_news e where e.provider_id = p_provider_id and e.news = 'failed') then
      return private.message_to_sms(queue_id,
        (select e.error_code from public.message_early_news e where e.provider_id = p_provider_id and e.news = 'failed'));
    end if;
    select e.news into best from public.message_early_news e
    where e.provider_id = p_provider_id and e.news in ('delivered', 'read')
    order by private.message_step(e.news) desc limit 1;
    if best is not null then
      perform private.message_forward(queue_id, best);
    end if;
    return jsonb_build_object('result', 'sent');
  end if;

  if row_now.status = 'sms_sending' then
    if accepted and p_provider_id is not null then
      update public.message_queue q set status = 'sms_sent', sms_id = p_provider_id, sms_sent_at = now() where q.id = queue_id;
      return jsonb_build_object('result', 'sms_sent');
    end if;
    update public.message_queue q
    set status = 'not_reached', error_code = left(coalesce(p_error, 'refused'), 200), finished_at = now()
    where q.id = queue_id;
    return jsonb_build_object('result', 'not_reached');
  end if;

  -- Anything else: this answer came twice. Nothing changes.
  return jsonb_build_object('result', 'already');
end;
$$;


-- ===== 12. The Worker: news from WhatsApp and the SMS company ===============
-- Each status only moves a row forward, so news that comes twice, or late,
-- changes nothing. A WhatsApp "failed" turns the message into an SMS once.

create function private.messenger_whatsapp_status(secret text, p_provider_id text, p_news text, p_error text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  row_now public.message_queue;
begin
  if not private.is_messenger(secret) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if p_provider_id is null or p_news not in ('sent', 'delivered', 'read', 'failed') then
    return jsonb_build_object('result', 'ignored');
  end if;

  select * into row_now from public.message_queue q where q.wa_id = p_provider_id for update;

  if row_now.id is null then
    -- An answer from the admin, or an automatic one.
    update public.patient_messages m
    set status = p_news
    where m.provider_id = p_provider_id and m.direction = 'out'
      and (p_news = 'failed' and m.status in ('waiting', 'sent')
           or p_news <> 'failed' and m.status is distinct from 'failed'
              and private.message_step(p_news) > private.message_step(coalesce(m.status, 'waiting')));
    if found or exists (select 1 from public.patient_messages m where m.provider_id = p_provider_id) then
      return jsonb_build_object('result', 'conversation');
    end if;
    -- Not known yet: keep it for when the number is saved.
    insert into public.message_early_news (provider_id, news, error_code)
    values (p_provider_id, p_news, left(p_error, 200))
    on conflict do nothing;
    return jsonb_build_object('result', 'kept_for_later');
  end if;

  if p_news = 'failed' then
    if row_now.status in ('sending', 'sent') then
      return private.message_to_sms(row_now.id, coalesce(p_error, 'failed'));
    end if;
    return jsonb_build_object('result', 'already');
  end if;

  if p_news in ('delivered', 'read') then
    perform private.message_forward(row_now.id, p_news);
    return jsonb_build_object('result', p_news);
  end if;
  return jsonb_build_object('result', 'already');
end;
$$;

create function private.messenger_sms_status(secret text, p_provider_id text, delivered boolean, p_error text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not private.is_messenger(secret) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  update public.message_queue q
  set status = case when delivered then 'sms_delivered' else 'not_reached' end,
      delivered_at = case when delivered then now() end,
      error_code = case when delivered then q.error_code else left(coalesce(p_error, 'failed'), 200) end,
      finished_at = now()
  where q.sms_id = p_provider_id and q.status = 'sms_sent';
  if found then
    return 'done';
  end if;
  return 'already';
end;
$$;


-- ===== 12b. The Worker: a message from a patient ============================
-- Kept once (the sender's number for it is unique). A quick reply:
--   like, keep: kept; dislike: the Worker asks "stop or keep?";
--   stop (button, or STOP by SMS): the phone is stopped at once.
-- Answers what the Worker should send back: ask_stop, stopped, kept, none.

create function private.messenger_incoming(secret text, from_phone text, via text, p_provider_id text,
                                           words text, p_button text, answers_provider_id text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  local_phone text := private.phone_local(from_phone);
  answers     bigint;
  pressed     text := p_button;
  new_id      bigint;
begin
  if not private.is_messenger(secret) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if local_phone is null or via not in ('whatsapp', 'sms') then
    return jsonb_build_object('reply', 'none', 'result', 'not_a_nigerian_phone');
  end if;

  -- STOP by SMS is the Stop button.
  if upper(regexp_replace(coalesce(words, ''), '[^A-Za-z]', '', 'g')) in ('STOP', 'UNSUBSCRIBE') then
    pressed := 'stop';
  end if;
  if pressed is not null and pressed not in ('like', 'dislike', 'stop', 'keep') then
    pressed := null;
  end if;

  select q.id into answers from public.message_queue q
  where q.wa_id = answers_provider_id or q.sms_id = answers_provider_id;

  insert into public.patient_messages (phone, patient_id, direction, channel, body, button, queue_id, provider_id)
  values (local_phone, private.patient_of_phone(local_phone), 'in', via,
          left(nullif(trim(coalesce(words, '')), ''), 4096), pressed, answers, p_provider_id)
  on conflict on constraint patient_messages_provider_id_key do nothing
  returning id into new_id;

  -- The same message delivered twice: do nothing the second time.
  if new_id is null then
    return jsonb_build_object('reply', 'none', 'result', 'already');
  end if;

  if pressed = 'stop' then
    insert into public.message_stops (phone, stopped, how, changed_by, changed_at)
    values (local_phone, true, via, null, now())
    on conflict (phone) do update set stopped = true, how = excluded.how, changed_by = null, changed_at = now();
    return jsonb_build_object('reply', 'stopped', 'to', private.phone_international(local_phone));
  end if;
  if pressed = 'dislike' then
    return jsonb_build_object('reply', 'ask_stop', 'to', private.phone_international(local_phone));
  end if;
  if pressed = 'keep' then
    return jsonb_build_object('reply', 'kept', 'to', private.phone_international(local_phone));
  end if;
  return jsonb_build_object('reply', 'none', 'result', 'kept');
end;
$$;

-- The Worker's own answers (the "stop or keep?" question, "Done"), kept in
-- the conversation so the admin sees the whole thing.
create function private.messenger_auto_reply(secret text, to_phone text, words text, p_provider_id text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  local_phone text := private.phone_local(to_phone);
begin
  if not private.is_messenger(secret) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if local_phone is null or coalesce(trim(words), '') = '' then
    return 'not_kept';
  end if;
  insert into public.patient_messages (phone, patient_id, direction, channel, body, provider_id, status)
  values (local_phone, private.patient_of_phone(local_phone), 'out', 'whatsapp', left(words, 4096),
          p_provider_id, case when p_provider_id is null then 'failed' else 'sent' end)
  on conflict on constraint patient_messages_provider_id_key do nothing;
  return 'done';
end;
$$;


-- ===== 13. Staff: stop or start a patient's messages ========================
-- The front desk or the admin, when the patient asks. Answers: stopped,
-- started, no_phone. Doing it twice changes nothing.

create function private.set_patient_messages(patient bigint, stop boolean)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  its_phone text;
  who       text;
begin
  if (select private.is_admin()) then
    who := 'admin';
  elsif (select private.is_front_desk()) then
    who := 'front_desk';
  else
    raise exception 'Only the front desk or the admin can do this' using errcode = '42501';
  end if;

  select phone into its_phone from public.patients where id = patient and voided_at is null;
  if its_phone is null then
    return 'no_phone';
  end if;

  insert into public.message_stops (phone, stopped, how, changed_by, changed_at)
  values (its_phone, stop, who, (select auth.uid()), now())
  on conflict (phone) do update
    set stopped = excluded.stopped, how = excluded.how,
        changed_by = excluded.changed_by, changed_at = now();

  insert into public.activity_log (actor_id, action, table_name, record_id, patient_id, changed_fields)
  values ((select auth.uid()), 'update', 'message_stops', patient::text, patient,
          array[case when stop then 'stopped' else 'started' end]);

  return case when stop then 'stopped' else 'started' end;
end;
$$;

-- What a patient's file shows: has a phone, stopped, how, when.
create function private.patient_messages_state(patient bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  its_phone text;
  stop_row  public.message_stops;
begin
  if not (select private.is_active_staff()) then
    raise exception 'Not signed in as active staff' using errcode = '42501';
  end if;
  select phone into its_phone from public.patients where id = patient;
  select * into stop_row from public.message_stops where phone = its_phone;
  return jsonb_build_object(
    'has_phone', its_phone is not null,
    'stopped', coalesce(stop_row.stopped, false),
    'how', stop_row.how,
    'changed_at', stop_row.changed_at,
    'can_change', (select private.is_admin()) or (select private.is_front_desk())
  );
end;
$$;


-- ===== 14. The admin: switch a kind on or off, and choose its channel =======

create function private.set_message_kind(kind_key text, turn_on boolean, how text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not (select private.is_admin()) then
    raise exception 'Only the admin can do this' using errcode = '42501';
  end if;
  if how not in ('whatsapp', 'sms') then
    return 'bad_channel';
  end if;
  update public.message_kinds
  set switched_on = turn_on, channel = how, changed_by = (select auth.uid()), changed_at = now()
  where key = kind_key;
  if not found then
    return 'unknown';
  end if;
  insert into public.activity_log (actor_id, action, table_name, record_id, changed_fields)
  values ((select auth.uid()), 'update', 'message_kinds', kind_key, array['switched_on', 'channel']);
  return 'done';
end;
$$;


-- ===== 15. The admin: how the messages went =================================
-- Counts by kind between two days. No names, no phones.

create function private.messages_summary(from_day date, to_day date)
returns table (kind text, waiting bigint, by_whatsapp bigint, by_sms bigint,
               not_reached bigint, cancelled bigint, likes bigint, dislikes bigint, stops bigint)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (select private.is_admin()) then
    raise exception 'Only the admin can see this' using errcode = '42501';
  end if;
  return query
  select k.key,
    count(q.id) filter (where q.status in ('waiting', 'sending', 'sms_sending')),
    count(q.id) filter (where q.status in ('sent', 'delivered', 'read')),
    count(q.id) filter (where q.status in ('sms_sent', 'sms_delivered')),
    count(q.id) filter (where q.status = 'not_reached'),
    count(q.id) filter (where q.status = 'cancelled'),
    (select count(*) from public.patient_messages m join public.message_queue mq on mq.id = m.queue_id
      where mq.kind = k.key and m.button = 'like' and mq.send_on between from_day and to_day),
    (select count(*) from public.patient_messages m join public.message_queue mq on mq.id = m.queue_id
      where mq.kind = k.key and m.button = 'dislike' and mq.send_on between from_day and to_day),
    (select count(*) from public.patient_messages m join public.message_queue mq on mq.id = m.queue_id
      where mq.kind = k.key and m.button = 'stop' and mq.send_on between from_day and to_day)
  from public.message_kinds k
  left join public.message_queue q on q.kind = k.key and q.send_on between from_day and to_day
  group by k.key, k.sort
  order by k.sort;
end;
$$;


-- ===== 16. The admin: the Messages place ===================================
-- One line per phone that wrote: who (the names on that phone), the last
-- message, when, how many unread, and whether a WhatsApp answer is still
-- allowed (WhatsApp allows free answers for 24 hours after the patient's
-- last message).

create function private.messages_inbox()
returns table (phone text, names text, last_words text, last_button text, last_at timestamptz,
               last_direction text, unread bigint, can_answer boolean, stopped boolean)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (select private.is_admin()) then
    raise exception 'Only the admin can read patients'' messages' using errcode = '42501';
  end if;
  return query
  select m.phone,
    (select string_agg(p.full_name, ', ' order by p.full_name) from public.patients p
      where p.phone = m.phone and p.voided_at is null),
    last_one.body, last_one.button, last_one.created_at, last_one.direction,
    count(*) filter (where m.direction = 'in' and m.read_at is null),
    max(m.created_at) filter (where m.direction = 'in' and m.channel = 'whatsapp') > now() - interval '24 hours',
    private.phone_stopped(m.phone)
  from public.patient_messages m
  cross join lateral (
    select body, button, created_at, direction from public.patient_messages l
    where l.phone = m.phone order by l.created_at desc, l.id desc limit 1
  ) last_one
  group by m.phone, last_one.body, last_one.button, last_one.created_at, last_one.direction
  having count(*) filter (where m.direction = 'in') > 0
  order by last_one.created_at desc
  limit 200;
end;
$$;

-- One conversation. Opening it marks the patient's messages read, and the
-- reading goes in the activity log under the patient (never the words).
create function private.messages_thread(with_phone text)
returns table (id bigint, direction text, channel text, body text, button text,
               status text, sent_by_name text, created_at timestamptz, about_kind text)
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not (select private.is_admin()) then
    raise exception 'Only the admin can read patients'' messages' using errcode = '42501';
  end if;

  update public.patient_messages pm
  set read_at = now(), read_by = (select auth.uid())
  where pm.phone = with_phone and pm.direction = 'in' and pm.read_at is null;

  insert into public.activity_log (actor_id, action, table_name, record_id, patient_id)
  values ((select auth.uid()), 'read', 'patient_messages',
          coalesce(private.patient_of_phone(with_phone)::text, 'shared phone'),
          private.patient_of_phone(with_phone));

  return query
  select m.id, m.direction, m.channel, m.body, m.button, m.status, s.full_name, m.created_at, q.kind
  from public.patient_messages m
  left join public.staff s on s.id = m.sent_by
  left join public.message_queue q on q.id = m.queue_id
  where m.phone = with_phone
  order by m.created_at, m.id
  limit 500;
end;
$$;

-- The admin answers on WhatsApp. Allowed within 24 hours of the patient's
-- last WhatsApp message. The same words to the same phone within 30
-- seconds are one answer (a double tap). Answers: id and the phone to send
-- to, or window_closed, stopped, already, empty.
create function private.messages_answer_start(to_phone text, words text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  clean  text := left(trim(coalesce(words, '')), 4096);
  new_id bigint;
begin
  if not (select private.is_admin()) then
    raise exception 'Only the admin can answer patients' using errcode = '42501';
  end if;
  if clean = '' then
    return jsonb_build_object('result', 'empty');
  end if;
  if private.phone_stopped(to_phone) then
    return jsonb_build_object('result', 'stopped');
  end if;
  if not exists (
    select 1 from public.patient_messages pm
    where pm.phone = to_phone and pm.direction = 'in' and pm.channel = 'whatsapp'
      and pm.created_at > now() - interval '24 hours'
  ) then
    return jsonb_build_object('result', 'window_closed');
  end if;

  -- Two taps at once: the second waits here, then finds the first.
  perform pg_advisory_xact_lock(hashtext('answer:' || to_phone));
  if exists (
    select 1 from public.patient_messages pm
    where pm.phone = to_phone and pm.direction = 'out' and pm.body = clean
      and pm.sent_by = (select auth.uid()) and pm.created_at > now() - interval '30 seconds'
  ) then
    return jsonb_build_object('result', 'already');
  end if;

  insert into public.patient_messages (phone, patient_id, direction, channel, body, status, sent_by)
  values (to_phone, private.patient_of_phone(to_phone), 'out', 'whatsapp', clean, 'waiting', (select auth.uid()))
  returning patient_messages.id into new_id;

  insert into public.activity_log (actor_id, action, table_name, record_id, patient_id)
  values ((select auth.uid()), 'insert', 'patient_messages', new_id::text, private.patient_of_phone(to_phone));

  return jsonb_build_object('result', 'send', 'id', new_id, 'to', private.phone_international(to_phone));
end;
$$;

-- After the Worker called WhatsApp with the admin's answer.
create function private.messages_answer_result(answer_id bigint, p_provider_id text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not (select private.is_admin()) then
    raise exception 'Only the admin can answer patients' using errcode = '42501';
  end if;
  update public.patient_messages pm
  set provider_id = p_provider_id,
      status = case when p_provider_id is null then 'failed' else 'sent' end
  where pm.id = answer_id and pm.direction = 'out' and pm.status = 'waiting' and pm.sent_by = (select auth.uid());
  if found then
    return 'done';
  end if;
  return 'already';
end;
$$;


-- ===== 17. What may be called, and by whom =================================
-- The Worker has no person signed in when Meta or the timer calls it, so
-- its doors (public.messenger_*) are open to anon. Each door runs as its
-- owner and checks the shared secret first; without it, it refuses. The
-- private functions behind them are closed to everybody else, and anon
-- still cannot reach the private schema. The staff functions are for
-- signed in staff only.

revoke execute on function private.messenger_queue_today(text)                          from public, anon, authenticated;
revoke execute on function private.messenger_claim(text)                                from public, anon, authenticated;
revoke execute on function private.messenger_sent(text, bigint, boolean, text, text)    from public, anon, authenticated;
revoke execute on function private.messenger_whatsapp_status(text, text, text, text)    from public, anon, authenticated;
revoke execute on function private.messenger_sms_status(text, text, boolean, text)      from public, anon, authenticated;
revoke execute on function private.messenger_incoming(text, text, text, text, text, text, text) from public, anon, authenticated;
revoke execute on function private.messenger_auto_reply(text, text, text, text)         from public, anon, authenticated;

revoke execute on function private.set_patient_messages(bigint, boolean)   from public, anon;
revoke execute on function private.patient_messages_state(bigint)          from public, anon;
revoke execute on function private.set_message_kind(text, boolean, text)   from public, anon;
revoke execute on function private.messages_summary(date, date)            from public, anon;
revoke execute on function private.messages_inbox()                        from public, anon;
revoke execute on function private.messages_thread(text)                   from public, anon;
revoke execute on function private.messages_answer_start(text, text)       from public, anon;
revoke execute on function private.messages_answer_result(bigint, text)    from public, anon;
grant  execute on function private.set_patient_messages(bigint, boolean)   to authenticated;
grant  execute on function private.patient_messages_state(bigint)          to authenticated;
grant  execute on function private.set_message_kind(text, boolean, text)   to authenticated;
grant  execute on function private.messages_summary(date, date)            to authenticated;
grant  execute on function private.messages_inbox()                        to authenticated;
grant  execute on function private.messages_thread(text)                   to authenticated;
grant  execute on function private.messages_answer_start(text, text)       to authenticated;
grant  execute on function private.messages_answer_result(bigint, text)    to authenticated;

-- The doors the Worker and the app call.
create function public.messenger_queue_today(secret text)
returns integer language sql security definer set search_path = ''
as $$ select private.messenger_queue_today(secret); $$;

create function public.messenger_claim(secret text)
returns jsonb language sql security definer set search_path = ''
as $$ select private.messenger_claim(secret); $$;

create function public.messenger_sent(secret text, queue_id bigint, accepted boolean,
                                      provider_id text default null, error text default null)
returns jsonb language sql security definer set search_path = ''
as $$ select private.messenger_sent(secret, queue_id, accepted, provider_id, error); $$;

create function public.messenger_whatsapp_status(secret text, provider_id text, news text, error text default null)
returns jsonb language sql security definer set search_path = ''
as $$ select private.messenger_whatsapp_status(secret, provider_id, news, error); $$;

create function public.messenger_sms_status(secret text, provider_id text, delivered boolean, error text default null)
returns text language sql security definer set search_path = ''
as $$ select private.messenger_sms_status(secret, provider_id, delivered, error); $$;

create function public.messenger_incoming(secret text, from_phone text, via text, provider_id text,
                                          words text default null, button text default null,
                                          answers_provider_id text default null)
returns jsonb language sql security definer set search_path = ''
as $$ select private.messenger_incoming(secret, from_phone, via, provider_id, words, button, answers_provider_id); $$;

create function public.messenger_auto_reply(secret text, to_phone text, words text, provider_id text default null)
returns text language sql security definer set search_path = ''
as $$ select private.messenger_auto_reply(secret, to_phone, words, provider_id); $$;

create function public.set_patient_messages(patient bigint, stop boolean)
returns text language sql security invoker set search_path = ''
as $$ select private.set_patient_messages(patient, stop); $$;

create function public.patient_messages_state(patient bigint)
returns jsonb language sql security invoker set search_path = ''
as $$ select private.patient_messages_state(patient); $$;

create function public.set_message_kind(kind_key text, turn_on boolean, how text)
returns text language sql security invoker set search_path = ''
as $$ select private.set_message_kind(kind_key, turn_on, how); $$;

create function public.messages_summary(from_day date, to_day date)
returns table (kind text, waiting bigint, by_whatsapp bigint, by_sms bigint,
               not_reached bigint, cancelled bigint, likes bigint, dislikes bigint, stops bigint)
language sql security invoker set search_path = ''
as $$ select * from private.messages_summary(from_day, to_day); $$;

create function public.messages_inbox()
returns table (phone text, names text, last_words text, last_button text, last_at timestamptz,
               last_direction text, unread bigint, can_answer boolean, stopped boolean)
language sql security invoker set search_path = ''
as $$ select * from private.messages_inbox(); $$;

create function public.messages_thread(with_phone text)
returns table (id bigint, direction text, channel text, body text, button text,
               status text, sent_by_name text, created_at timestamptz, about_kind text)
language sql security invoker set search_path = ''
as $$ select * from private.messages_thread(with_phone); $$;

create function public.messages_answer_start(to_phone text, words text)
returns jsonb language sql security invoker set search_path = ''
as $$ select private.messages_answer_start(to_phone, words); $$;

create function public.messages_answer_result(answer_id bigint, provider_id text default null)
returns text language sql security invoker set search_path = ''
as $$ select private.messages_answer_result(answer_id, provider_id); $$;

revoke execute on function public.messenger_queue_today(text)                          from public;
revoke execute on function public.messenger_claim(text)                                from public;
revoke execute on function public.messenger_sent(text, bigint, boolean, text, text)    from public;
revoke execute on function public.messenger_whatsapp_status(text, text, text, text)    from public;
revoke execute on function public.messenger_sms_status(text, text, boolean, text)      from public;
revoke execute on function public.messenger_incoming(text, text, text, text, text, text, text) from public;
revoke execute on function public.messenger_auto_reply(text, text, text, text)         from public;
grant  execute on function public.messenger_queue_today(text)                          to anon, authenticated;
grant  execute on function public.messenger_claim(text)                                to anon, authenticated;
grant  execute on function public.messenger_sent(text, bigint, boolean, text, text)    to anon, authenticated;
grant  execute on function public.messenger_whatsapp_status(text, text, text, text)    to anon, authenticated;
grant  execute on function public.messenger_sms_status(text, text, boolean, text)      to anon, authenticated;
grant  execute on function public.messenger_incoming(text, text, text, text, text, text, text) to anon, authenticated;
grant  execute on function public.messenger_auto_reply(text, text, text, text)         to anon, authenticated;

revoke execute on function public.set_patient_messages(bigint, boolean)   from public, anon;
revoke execute on function public.patient_messages_state(bigint)          from public, anon;
revoke execute on function public.set_message_kind(text, boolean, text)   from public, anon;
revoke execute on function public.messages_summary(date, date)            from public, anon;
revoke execute on function public.messages_inbox()                        from public, anon;
revoke execute on function public.messages_thread(text)                   from public, anon;
revoke execute on function public.messages_answer_start(text, text)       from public, anon;
revoke execute on function public.messages_answer_result(bigint, text)    from public, anon;
grant  execute on function public.set_patient_messages(bigint, boolean)   to authenticated;
grant  execute on function public.patient_messages_state(bigint)          to authenticated;
grant  execute on function public.set_message_kind(text, boolean, text)   to authenticated;
grant  execute on function public.messages_summary(date, date)            to authenticated;
grant  execute on function public.messages_inbox()                        to authenticated;
grant  execute on function public.messages_thread(text)                   to authenticated;
grant  execute on function public.messages_answer_start(text, text)       to authenticated;
grant  execute on function public.messages_answer_result(bigint, text)    to authenticated;
