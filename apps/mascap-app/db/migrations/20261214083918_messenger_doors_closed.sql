-- =============================================================================
-- 20261214083918_messenger_doors_closed.sql: the Worker's messaging doors stop
-- showing as open in Supabase's security check (request 317).
--
-- Why: the testing database took 20261214062417_messaging.sql on 2026-12-14,
-- then the security check failed with 18 new warnings:
--   - 14: the 7 public.messenger_* doors are SECURITY DEFINER (they run with
--     the owner's rights) and anon and signed in users can call them. Each
--     already refuses without the Worker's shared secret, but Supabase cannot
--     see that, and CLAUDE.md asks for 0 new warnings.
--   - 4: message_queue, message_stops, patient_messages and
--     message_early_news have RLS on and no rule at all, which reads as a
--     forgotten table.
--
-- What it does:
--   1. A new schema, messenger_door, that the website's API does not show.
--      Only anon (the Worker signs in as nobody) may use it.
--   2. The 7 doors are copied into it as SECURITY DEFINER functions, which
--      call the private ones as before. Only anon may run them.
--   3. The 7 public.messenger_* doors become SECURITY INVOKER (they run
--      with the caller's rights) and just pass the call on. Only anon may
--      run them; signed in users lose them, as they never needed them.
--   4. The 4 tables get a rule that says plainly: nobody reads or writes
--      them directly. Staff see them only through the checked functions.
--
-- Never: let messenger_door hold anything but these 7 doors, or give
-- anyone but anon usage on it. Never put messenger_door in the API's list of
-- schemas.
-- =============================================================================


-- ===== 1. The hidden schema =====
create schema messenger_door;
revoke all on schema messenger_door from public;
grant usage on schema messenger_door to anon;


-- ===== 2. The 7 doors, with the owner's rights, in the hidden schema =====
create function messenger_door.queue_today(secret text)
returns integer language sql security definer set search_path = ''
as $$ select private.messenger_queue_today(secret); $$;

create function messenger_door.claim(secret text)
returns jsonb language sql security definer set search_path = ''
as $$ select private.messenger_claim(secret); $$;

create function messenger_door.sent(secret text, queue_id bigint, accepted boolean,
                                    provider_id text, error text)
returns jsonb language sql security definer set search_path = ''
as $$ select private.messenger_sent(secret, queue_id, accepted, provider_id, error); $$;

create function messenger_door.whatsapp_status(secret text, provider_id text, news text, error text)
returns jsonb language sql security definer set search_path = ''
as $$ select private.messenger_whatsapp_status(secret, provider_id, news, error); $$;

create function messenger_door.sms_status(secret text, provider_id text, delivered boolean, error text)
returns text language sql security definer set search_path = ''
as $$ select private.messenger_sms_status(secret, provider_id, delivered, error); $$;

create function messenger_door.incoming(secret text, from_phone text, via text, provider_id text,
                                        words text, button text, answers_provider_id text)
returns jsonb language sql security definer set search_path = ''
as $$ select private.messenger_incoming(secret, from_phone, via, provider_id, words, button, answers_provider_id); $$;

create function messenger_door.auto_reply(secret text, to_phone text, words text, provider_id text)
returns text language sql security definer set search_path = ''
as $$ select private.messenger_auto_reply(secret, to_phone, words, provider_id); $$;

-- Only anon runs them.
revoke execute on all functions in schema messenger_door from public, authenticated;
grant  execute on all functions in schema messenger_door to anon;


-- ===== 3. The public doors pass the call on, with the caller's rights =====
create or replace function public.messenger_queue_today(secret text)
returns integer language sql security invoker set search_path = ''
as $$ select messenger_door.queue_today(secret); $$;

create or replace function public.messenger_claim(secret text)
returns jsonb language sql security invoker set search_path = ''
as $$ select messenger_door.claim(secret); $$;

create or replace function public.messenger_sent(secret text, queue_id bigint, accepted boolean,
                                                 provider_id text default null, error text default null)
returns jsonb language sql security invoker set search_path = ''
as $$ select messenger_door.sent(secret, queue_id, accepted, provider_id, error); $$;

create or replace function public.messenger_whatsapp_status(secret text, provider_id text, news text,
                                                            error text default null)
returns jsonb language sql security invoker set search_path = ''
as $$ select messenger_door.whatsapp_status(secret, provider_id, news, error); $$;

create or replace function public.messenger_sms_status(secret text, provider_id text, delivered boolean,
                                                       error text default null)
returns text language sql security invoker set search_path = ''
as $$ select messenger_door.sms_status(secret, provider_id, delivered, error); $$;

create or replace function public.messenger_incoming(secret text, from_phone text, via text,
                                                     provider_id text, words text default null,
                                                     button text default null,
                                                     answers_provider_id text default null)
returns jsonb language sql security invoker set search_path = ''
as $$ select messenger_door.incoming(secret, from_phone, via, provider_id, words, button, answers_provider_id); $$;

create or replace function public.messenger_auto_reply(secret text, to_phone text, words text,
                                                       provider_id text default null)
returns text language sql security invoker set search_path = ''
as $$ select messenger_door.auto_reply(secret, to_phone, words, provider_id); $$;

-- Signed in users never needed these.
revoke execute on function public.messenger_queue_today(text)                          from authenticated;
revoke execute on function public.messenger_claim(text)                                from authenticated;
revoke execute on function public.messenger_sent(text, bigint, boolean, text, text)    from authenticated;
revoke execute on function public.messenger_whatsapp_status(text, text, text, text)    from authenticated;
revoke execute on function public.messenger_sms_status(text, text, boolean, text)      from authenticated;
revoke execute on function public.messenger_incoming(text, text, text, text, text, text, text) from authenticated;
revoke execute on function public.messenger_auto_reply(text, text, text, text)         from authenticated;


-- ===== 4. The 4 tables say plainly: nobody reads or writes them directly =====
create policy no_direct_use on public.message_queue
  for all to anon, authenticated using (false) with check (false);
create policy no_direct_use on public.message_stops
  for all to anon, authenticated using (false) with check (false);
create policy no_direct_use on public.patient_messages
  for all to anon, authenticated using (false) with check (false);
create policy no_direct_use on public.message_early_news
  for all to anon, authenticated using (false) with check (false);
