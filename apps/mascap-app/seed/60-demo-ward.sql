-- 60-demo-ward.sql: made up inpatients and debts, so the demo can show Discharge,
-- Outstanding balances and Write off the debt (Anthony, 2026-12-02: "the demos
-- follow the app"). Made up people only. Runs after the staff exist (40) and the
-- tidy (50). Times are relative to now, so the nightly rebuild keeps them fresh.
--
-- Ngozi Peters: admitted, paid in full: Discharge offers Complete the discharge.
-- Emeka Dibia: admitted, owes 30,000: Discharge offers Discharge on credit.
-- Funke Adebayo: discharged on credit, owes 30,000: on Outstanding balances.
-- Tunde Bello: an outpatient with unpaid drugs from 3 days ago (4,500).

insert into public.patients (full_name, date_of_birth, sex, phone, created_by) values
  ('Ngozi Peters',  '1979-03-14', 'female', '08031110001', '00000000-0000-0000-0000-0000000d0001'),
  ('Emeka Dibia',   '1968-11-02', 'male',   '08031110002', '00000000-0000-0000-0000-0000000d0001'),
  ('Funke Adebayo', '1985-07-21', 'female', '08031110003', '00000000-0000-0000-0000-0000000d0001'),
  ('Tunde Bello',   '1990-01-30', 'male',   '08031110004', '00000000-0000-0000-0000-0000000d0001');

insert into public.admissions (patient_id, admitted_at, admitted_by)
select id, now() - interval '3 days', '00000000-0000-0000-0000-0000000d0001'
from public.patients where full_name in ('Ngozi Peters', 'Emeka Dibia', 'Funke Adebayo');

insert into public.payments (patient_id, amount, purpose, mode, received_by, received_at)
select id,
       case full_name when 'Ngozi Peters' then 100000 else 50000 end,
       'deposit', 'cash', '00000000-0000-0000-0000-0000000d0001', now() - interval '3 days'
from public.patients where full_name in ('Ngozi Peters', 'Emeka Dibia', 'Funke Adebayo');

-- The bills are made as the demo doctor makes them, through the app's own function.
begin;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000d0002"}', true);
set local role authenticated;
select public.add_bill((select id from public.patients where full_name = 'Ngozi Peters'),
  '[{"kind": "bed_regular", "item": "Bed space: Regular", "amount": 20000}]', 'Ward stay');
select public.add_bill((select id from public.patients where full_name = 'Emeka Dibia'),
  '[{"kind": "bed_regular", "item": "Bed space: Regular", "amount": 80000}]', 'Ward stay');
select public.add_bill((select id from public.patients where full_name = 'Funke Adebayo'),
  '[{"kind": "bed_regular", "item": "Bed space: Regular", "amount": 80000}]', 'Ward stay');
-- Funke goes home on credit, with the demo doctor's PIN (1234).
select public.discharge_patient((select id from public.patients where full_name = 'Funke Adebayo'), '1234', true);
commit;
update public.admissions set discharged_at = now() - interval '1 day'
 where patient_id = (select id from public.patients where full_name = 'Funke Adebayo');

-- Tunde Bello's drugs, prescribed 3 days ago and never paid for.
insert into public.prescriptions (patient_id, prescribed_by, prescribed_at, status)
select id, '00000000-0000-0000-0000-0000000d0002', now() - interval '3 days', 'awaiting_payment'
from public.patients where full_name = 'Tunde Bello';
insert into public.prescription_items (prescription_id, drug, strength, price)
select p.id, 'Amoxicillin', '500 mg capsule', 4500
from public.prescriptions p join public.patients pt on pt.id = p.patient_id where pt.full_name = 'Tunde Bello';
