-- =============================================================================
-- 20261216050433_baby_name_and_family.sql
--
-- What this is: "Add name" on a baby's file. The baby born here is saved as
-- "Baby of <mother>" (request 325). When staff add the baby's name and the
-- family name, the file takes that name, and the mother and her babies
-- become one family with a family card, marked antenatal.
--
-- Why: Anthony, 2026-12-15 and 2026-12-16 (request 335): "Add the baby's
-- name. You are adding. You are not giving it." "Until the name of the baby
-- is added, we do not create anything again except what we already have in
-- the system. So during when the name is added, that's when we actually
-- create [the family]... family antenatal." "the system can just fill the
-- mother's surname to become the family [name]... they can change it." "It's
-- just like making it easier to just locate the baby on his own."
--
-- Rules:
--   - add_baby_name(baby, name, family name) works only on a file made by
--     Baby born that still says "Baby of". Once named, a second tap answers
--     "already_named"; later changes go through Edit patient as for anybody.
--   - Who: staff who may use the baby's record (the same as Baby born), or
--     the Front Desk, which registers and edits patients.
--   - The file becomes "<name> <family name>".
--   - The family: if the mother is in a family already, the baby is in it
--     (Baby born put it there). If not, a family is made now, named with the
--     family name, with the mother's phone and address, marked antenatal,
--     and the mother and every baby of hers without a family join it.
--   - The mother stays in antenatal; nothing else about her changes.
--   - Logged: the name change and the new family, naming records, never the
--     names.
--
-- Never: rename a file that is not a baby born here, or one already named.
-- =============================================================================


-- ===== 1. A family made at a birth is marked antenatal =====

alter table public.families
  add column kind text not null default 'family' check (kind in ('family', 'antenatal'));


-- ===== 2. What the Add name window needs =====
-- For a baby born here and not yet named: the mother's name and the family
-- name to fill in (her surname, the last word of her name). Null otherwise,
-- so the button does not show.

create function private.baby_name_start(baby bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  kid public.patients;
  mum public.patients;
begin
  if not (private.can_use_record(baby) or (select private.is_front_desk())) then
    return null;
  end if;
  select * into kid from public.patients where id = baby;
  if kid.id is null or kid.full_name not like 'Baby of %' then
    return null;
  end if;
  select m.* into mum
  from public.births b join public.patients m on m.id = b.mother_id
  where b.baby_id = baby;
  if mum.id is null then
    return null;
  end if;
  return jsonb_build_object(
    'mother_name', mum.full_name,
    'family_name', regexp_replace(trim(mum.full_name), '^.*\s', '')
  );
end;
$$;

revoke execute on function private.baby_name_start(bigint) from public, anon;
grant  execute on function private.baby_name_start(bigint) to authenticated;

create function public.baby_name_start(baby bigint)
returns jsonb language sql security invoker set search_path = ''
as $$ select private.baby_name_start(baby); $$;

revoke execute on function public.baby_name_start(bigint) from public, anon;
grant  execute on function public.baby_name_start(bigint) to authenticated;


-- ===== 3. Add name =====
-- Answers 'named', 'already_named' (a second tap, or somebody else did it)
-- or 'not_a_baby'. Refuses a name that is empty or too long.

create function private.add_baby_name(baby bigint, baby_name text, family_name text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  clean_name text := regexp_replace(trim(coalesce(baby_name, '')), '\s+', ' ', 'g');
  clean_family text := regexp_replace(trim(coalesce(family_name, '')), '\s+', ' ', 'g');
  kid public.patients;
  mum public.patients;
  family bigint;
begin
  if not (private.can_use_record(baby) or (select private.is_front_desk())) then
    raise exception 'Open the patient''s record first' using errcode = '42501';
  end if;
  if char_length(clean_name) not between 1 and 80 then
    raise exception 'Type the baby''s name' using errcode = '22023';
  end if;
  if char_length(clean_family) not between 2 and 60 then
    raise exception 'Type the family name' using errcode = '22023';
  end if;

  -- The lock: two taps at once wait here, and the second finds it named.
  select * into kid from public.patients where id = baby for update;
  if kid.id is null or not exists (select 1 from public.births where baby_id = baby) then
    return 'not_a_baby';
  end if;
  if kid.full_name not like 'Baby of %' then
    return 'already_named';
  end if;
  select m.* into mum
  from public.births b join public.patients m on m.id = b.mother_id
  where b.baby_id = baby
  for update of m;

  -- The family: hers if she has one, else a new one made now.
  family := mum.family_id;
  if family is null then
    insert into public.families (name, phone, address, town, lga, state, country, kind, created_by)
    values (clean_family,
            case when mum.phone ~ '^0[0-9]{10}$' then mum.phone end,
            left(mum.address, 200), left(mum.town, 80), left(mum.lga, 80), left(mum.state, 80),
            coalesce(nullif(mum.country, ''), 'Nigeria'), 'antenatal', me)
    returning id into family;
    update public.patients set family_id = family where id = mum.id;
    update public.patients set family_id = family
    where family_id is null and id in (select baby_id from public.births where mother_id = mum.id);
    insert into public.activity_log (actor_id, action, table_name, record_id, patient_id, changed_fields)
    values (me, 'insert', 'families', family::text, mum.id, array['family_id']);
  end if;

  update public.patients
  set full_name = left(clean_name || ' ' || clean_family, 120), family_id = family
  where id = baby;
  insert into public.activity_log (actor_id, action, table_name, record_id, patient_id, changed_fields)
  values (me, 'update', 'patients', baby::text, baby, array['full_name']);
  return 'named';
end;
$$;

revoke execute on function private.add_baby_name(bigint, text, text) from public, anon;
grant  execute on function private.add_baby_name(bigint, text, text) to authenticated;

create function public.add_baby_name(baby bigint, baby_name text, family_name text)
returns text language sql security invoker set search_path = ''
as $$ select private.add_baby_name(baby, baby_name, family_name); $$;

revoke execute on function public.add_baby_name(bigint, text, text) from public, anon;
grant  execute on function public.add_baby_name(bigint, text, text) to authenticated;
