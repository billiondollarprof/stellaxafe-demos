-- =============================================================================
-- 20261216071744_pin_before_yes.sql
--
-- What this is: the 7 actions where staff only tap "yes" now need the
-- person's own PIN, checked here: Admit, Stop or Start messages, Pregnancy
-- ended another way, Cancel this bill, Cancel this lab result, Disconnect
-- Google Drive, and switching a message on or off.
--
-- Why: Anthony, 2026-12-15 and 2026-12-16 (request 334): "someone can easily
-- click [a] button and be talking... the moment they want to enter PIN,
-- their mind will try to reason. So if they will try to do something by
-- mistake, they will stop." "The only places is a place where they don't
-- even need to select any detail... they just need to say yes." "It's just
-- 4-digit PIN. They all need the PIN, actually."
--
-- Rules:
--   - Each public door takes one more argument, pin, and checks it first
--     with the same lock as the lock screen (5 wrong tries lock the PIN).
--     The answer is 'no_pin', 'locked' or 'wrong_pin' when it refuses;
--     otherwise the action answers exactly as before.
--   - The old doors without a PIN are removed, so nobody can skip it.
--   - The actions themselves (the private functions) do not change.
--
-- Never: do one of these 7 actions without the signed in person's own
-- correct PIN.
-- =============================================================================


-- ===== 1. The PIN check every door asks first =====
-- 'ok', or the word the screen shows: 'no_pin', 'locked', 'wrong_pin'.

create function private.pin_first(pin text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  checked text := private.check_my_pin(pin);
begin
  if checked = 'ok' then return 'ok'; end if;
  if checked in ('no_pin', 'locked') then return checked; end if;
  return 'wrong_pin';
end;
$$;

revoke execute on function private.pin_first(text) from public, anon;
grant  execute on function private.pin_first(text) to authenticated;


-- ===== 2. The old doors without a PIN go =====

drop function public.admit_patient(bigint);
drop function public.set_patient_messages(bigint, boolean);
drop function public.end_pregnancy(bigint);
drop function public.void_bill(bigint);
drop function public.cancel_lab_result(bigint, text);
drop function public.disconnect_drive();
drop function public.set_message_kind(text, boolean, text);


-- ===== 3. The new doors: the PIN, then the action as before =====

create function public.admit_patient(patient bigint, pin text)
returns text language plpgsql security invoker set search_path = ''
as $$
declare gate text := private.pin_first(pin);
begin
  if gate <> 'ok' then return gate; end if;
  return private.admit_patient(patient);
end;
$$;

create function public.set_patient_messages(patient bigint, stop boolean, pin text)
returns text language plpgsql security invoker set search_path = ''
as $$
declare gate text := private.pin_first(pin);
begin
  if gate <> 'ok' then return gate; end if;
  return private.set_patient_messages(patient, stop);
end;
$$;

create function public.end_pregnancy(pregnancy bigint, pin text)
returns text language plpgsql security invoker set search_path = ''
as $$
declare gate text := private.pin_first(pin);
begin
  if gate <> 'ok' then return gate; end if;
  return private.end_pregnancy(pregnancy);
end;
$$;

create function public.void_bill(bill bigint, pin text)
returns text language plpgsql security invoker set search_path = ''
as $$
declare gate text := private.pin_first(pin);
begin
  if gate <> 'ok' then return gate; end if;
  return private.void_bill(bill);
end;
$$;

create function public.cancel_lab_result(result_id bigint, why text, pin text)
returns text language plpgsql security invoker set search_path = ''
as $$
declare gate text := private.pin_first(pin);
begin
  if gate <> 'ok' then return gate; end if;
  return private.cancel_lab_result(result_id, why);
end;
$$;

-- Disconnect answered nothing before; it now answers 'disconnected'.
create function public.disconnect_drive(pin text)
returns text language plpgsql security invoker set search_path = ''
as $$
declare gate text := private.pin_first(pin);
begin
  if gate <> 'ok' then return gate; end if;
  perform private.disconnect_drive();
  return 'disconnected';
end;
$$;

create function public.set_message_kind(kind_key text, turn_on boolean, how text, pin text)
returns text language plpgsql security invoker set search_path = ''
as $$
declare gate text := private.pin_first(pin);
begin
  if gate <> 'ok' then return gate; end if;
  return private.set_message_kind(kind_key, turn_on, how);
end;
$$;


-- ===== 4. Signed in staff only =====

revoke execute on function public.admit_patient(bigint, text) from public, anon;
revoke execute on function public.set_patient_messages(bigint, boolean, text) from public, anon;
revoke execute on function public.end_pregnancy(bigint, text) from public, anon;
revoke execute on function public.void_bill(bigint, text) from public, anon;
revoke execute on function public.cancel_lab_result(bigint, text, text) from public, anon;
revoke execute on function public.disconnect_drive(text) from public, anon;
revoke execute on function public.set_message_kind(text, boolean, text, text) from public, anon;

grant execute on function public.admit_patient(bigint, text) to authenticated;
grant execute on function public.set_patient_messages(bigint, boolean, text) to authenticated;
grant execute on function public.end_pregnancy(bigint, text) to authenticated;
grant execute on function public.void_bill(bigint, text) to authenticated;
grant execute on function public.cancel_lab_result(bigint, text, text) to authenticated;
grant execute on function public.disconnect_drive(text) to authenticated;
grant execute on function public.set_message_kind(text, boolean, text, text) to authenticated;
