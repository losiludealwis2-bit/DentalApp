-- =====================================================================
-- Dental clinic booking system : Supabase schema
-- Run this whole file once in Supabase Dashboard > SQL Editor.
-- =====================================================================

create extension if not exists btree_gist;

-- ---------------------------------------------------------------------
-- Settings (single row)
-- ---------------------------------------------------------------------
create table if not exists public.clinic_settings (
  id                 int primary key default 1 check (id = 1),
  clinic_name        text not null default 'Smile Dental Clinic',
  timezone           text not null default 'Asia/Colombo',
  slot_step_minutes  int  not null default 30 check (slot_step_minutes between 5 and 240),
  min_notice_hours   int  not null default 2  check (min_notice_hours >= 0),
  max_days_ahead     int  not null default 60 check (max_days_ahead > 0)
);
insert into public.clinic_settings default values on conflict do nothing;

-- ---------------------------------------------------------------------
-- Staff (users allowed to use the dashboard)
-- ---------------------------------------------------------------------
create table if not exists public.staff (
  user_id uuid primary key references auth.users(id) on delete cascade,
  role    text not null default 'staff' check (role in ('admin', 'staff'))
);

create or replace function public.is_staff()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (select 1 from public.staff where user_id = auth.uid());
$$;

-- ---------------------------------------------------------------------
-- Catalogue
-- ---------------------------------------------------------------------
create table if not exists public.services (
  id               uuid primary key default gen_random_uuid(),
  name             text not null,
  duration_minutes int  not null check (duration_minutes between 5 and 480),
  price            numeric(10,2),
  active           boolean not null default true,
  created_at       timestamptz not null default now()
);

create table if not exists public.dentists (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  specialty  text,
  active     boolean not null default true,
  created_at timestamptz not null default now()
);

-- weekday: 0 = Sunday ... 6 = Saturday. Several rows per day allowed (e.g. split shifts).
create table if not exists public.working_hours (
  id         uuid primary key default gen_random_uuid(),
  dentist_id uuid not null references public.dentists(id) on delete cascade,
  weekday    smallint not null check (weekday between 0 and 6),
  start_time time not null,
  end_time   time not null,
  check (end_time > start_time)
);
create index if not exists working_hours_dentist_idx on public.working_hours(dentist_id, weekday);

create table if not exists public.time_off (
  id         uuid primary key default gen_random_uuid(),
  dentist_id uuid not null references public.dentists(id) on delete cascade,
  starts_at  timestamptz not null,
  ends_at    timestamptz not null,
  reason     text,
  check (ends_at > starts_at)
);

-- ---------------------------------------------------------------------
-- Appointments
-- ---------------------------------------------------------------------
create table if not exists public.appointments (
  id            uuid primary key default gen_random_uuid(),
  dentist_id    uuid not null references public.dentists(id) on delete restrict,
  service_id    uuid not null references public.services(id) on delete restrict,
  patient_name  text not null check (char_length(patient_name) between 2 and 120),
  patient_email text not null check (patient_email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  patient_phone text not null check (char_length(patient_phone) between 5 and 30),
  notes         text check (char_length(notes) <= 1000),
  starts_at     timestamptz not null,
  ends_at       timestamptz not null,
  status        text not null default 'booked'
                check (status in ('booked', 'confirmed', 'completed', 'cancelled', 'no_show')),
  cancel_token  uuid not null default gen_random_uuid() unique,
  created_at    timestamptz not null default now(),
  check (ends_at > starts_at),
  -- The database itself refuses overlapping bookings for the same dentist.
  constraint no_double_booking exclude using gist (
    dentist_id with =,
    tstzrange(starts_at, ends_at) with &&
  ) where (status in ('booked', 'confirmed', 'completed'))
);
create index if not exists appointments_starts_idx on public.appointments(starts_at);

-- ---------------------------------------------------------------------
-- Availability
-- ---------------------------------------------------------------------
create or replace function public.get_available_slots(
  p_dentist uuid,
  p_service uuid,
  p_date    date
)
returns table (slot_start timestamptz)
language plpgsql stable security definer
set search_path = public
as $$
declare
  s    public.clinic_settings;
  dur  int;
  wd   int;
  wh   record;
  t    timestamp;
  st   timestamptz;
  en   timestamptz;
begin
  select * into s from public.clinic_settings where id = 1;

  select duration_minutes into dur from public.services where id = p_service and active;
  if dur is null then return; end if;

  if not exists (select 1 from public.dentists where id = p_dentist and active) then
    return;
  end if;

  if p_date < (now() at time zone s.timezone)::date
     or p_date > (now() at time zone s.timezone)::date + s.max_days_ahead then
    return;
  end if;

  wd := extract(dow from p_date)::int;

  for wh in
    select start_time, end_time
    from public.working_hours
    where dentist_id = p_dentist and weekday = wd
    order by start_time
  loop
    t := p_date + wh.start_time;
    while t + make_interval(mins => dur) <= p_date + wh.end_time loop
      st := t at time zone s.timezone;
      en := st + make_interval(mins => dur);

      if st >= now() + make_interval(hours => s.min_notice_hours)
         and not exists (
           select 1 from public.appointments a
           where a.dentist_id = p_dentist
             and a.status in ('booked', 'confirmed', 'completed')
             and tstzrange(a.starts_at, a.ends_at) && tstzrange(st, en)
         )
         and not exists (
           select 1 from public.time_off o
           where o.dentist_id = p_dentist
             and tstzrange(o.starts_at, o.ends_at) && tstzrange(st, en)
         )
      then
        slot_start := st;
        return next;
      end if;

      t := t + make_interval(mins => s.slot_step_minutes);
    end loop;
  end loop;
end;
$$;

-- ---------------------------------------------------------------------
-- Booking (public). Re-validates the slot server-side, then inserts.
-- ---------------------------------------------------------------------
create or replace function public.book_appointment(
  p_dentist uuid,
  p_service uuid,
  p_start   timestamptz,
  p_name    text,
  p_email   text,
  p_phone   text,
  p_notes   text default null
)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  s    public.clinic_settings;
  dur  int;
  appt public.appointments;
begin
  select * into s from public.clinic_settings where id = 1;
  select duration_minutes into dur from public.services where id = p_service and active;
  if dur is null then raise exception 'invalid_service'; end if;

  if not exists (
    select 1
    from public.get_available_slots(p_dentist, p_service, (p_start at time zone s.timezone)::date) g
    where g.slot_start = p_start
  ) then
    raise exception 'slot_taken';
  end if;

  begin
    insert into public.appointments
      (dentist_id, service_id, patient_name, patient_email, patient_phone, notes, starts_at, ends_at)
    values
      (p_dentist, p_service, trim(p_name), trim(p_email), trim(p_phone), nullif(trim(p_notes), ''),
       p_start, p_start + make_interval(mins => dur))
    returning * into appt;
  exception
    when exclusion_violation then
      raise exception 'slot_taken';
    when check_violation then
      raise exception 'invalid_details';
  end;

  return jsonb_build_object(
    'id', appt.id,
    'cancel_token', appt.cancel_token,
    'starts_at', appt.starts_at,
    'ends_at', appt.ends_at
  );
end;
$$;

-- ---------------------------------------------------------------------
-- Self-service view / cancel by secret token (public)
-- ---------------------------------------------------------------------
create or replace function public.get_appointment_by_token(p_token uuid)
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select jsonb_build_object(
    'starts_at', a.starts_at,
    'ends_at', a.ends_at,
    'status', a.status,
    'service', sv.name,
    'dentist', d.name,
    'patient_name', a.patient_name
  )
  from public.appointments a
  join public.services sv on sv.id = a.service_id
  join public.dentists d  on d.id  = a.dentist_id
  where a.cancel_token = p_token;
$$;

create or replace function public.cancel_appointment(p_token uuid)
returns boolean
language plpgsql volatile security definer
set search_path = public
as $$
declare n int;
begin
  update public.appointments
     set status = 'cancelled'
   where cancel_token = p_token
     and status in ('booked', 'confirmed')
     and starts_at > now();
  get diagnostics n = row_count;
  return n > 0;
end;
$$;

-- ---------------------------------------------------------------------
-- Row Level Security
-- ---------------------------------------------------------------------
alter table public.clinic_settings enable row level security;
alter table public.staff           enable row level security;
alter table public.services        enable row level security;
alter table public.dentists        enable row level security;
alter table public.working_hours   enable row level security;
alter table public.time_off        enable row level security;
alter table public.appointments    enable row level security;

-- Public read of catalogue data (needed by the booking page)
drop policy if exists "public read settings" on public.clinic_settings;
create policy "public read settings" on public.clinic_settings for select using (true);

drop policy if exists "public read services" on public.services;
create policy "public read services" on public.services for select using (active or public.is_staff());

drop policy if exists "public read dentists" on public.dentists;
create policy "public read dentists" on public.dentists for select using (active or public.is_staff());

drop policy if exists "public read hours" on public.working_hours;
create policy "public read hours" on public.working_hours for select using (true);

-- Staff can do everything
do $$
declare t text;
begin
  foreach t in array array['clinic_settings','services','dentists','working_hours','time_off','appointments']
  loop
    execute format('drop policy if exists "staff all" on public.%I', t);
    execute format(
      'create policy "staff all" on public.%I for all to authenticated using (public.is_staff()) with check (public.is_staff())', t);
  end loop;
end $$;

drop policy if exists "staff read self" on public.staff;
create policy "staff read self" on public.staff for select to authenticated using (user_id = auth.uid());

-- Patients (anon) never read or write appointments directly: only via the functions below.

-- ---------------------------------------------------------------------
-- Function permissions
-- ---------------------------------------------------------------------
revoke all on function public.get_available_slots(uuid, uuid, date) from public;
revoke all on function public.book_appointment(uuid, uuid, timestamptz, text, text, text, text) from public;
revoke all on function public.get_appointment_by_token(uuid) from public;
revoke all on function public.cancel_appointment(uuid) from public;
revoke all on function public.is_staff() from public;

grant execute on function public.get_available_slots(uuid, uuid, date) to anon, authenticated;
grant execute on function public.book_appointment(uuid, uuid, timestamptz, text, text, text, text) to anon, authenticated;
grant execute on function public.get_appointment_by_token(uuid) to anon, authenticated;
grant execute on function public.cancel_appointment(uuid) to anon, authenticated;
grant execute on function public.is_staff() to anon, authenticated;

-- ---------------------------------------------------------------------
-- Sample data (safe to delete)
-- ---------------------------------------------------------------------
insert into public.services (name, duration_minutes, price)
select * from (values
  ('Check-up & cleaning', 30, 50.00),
  ('Filling',             45, 90.00),
  ('Teeth whitening',     60, 150.00),
  ('Root canal',          90, 300.00)
) v(name, duration_minutes, price)
where not exists (select 1 from public.services);

with d as (
  insert into public.dentists (name, specialty)
  select * from (values ('Dr. A. Perera', 'General dentistry'), ('Dr. S. Fernando', 'Orthodontics')) v(n, s)
  where not exists (select 1 from public.dentists)
  returning id
)
insert into public.working_hours (dentist_id, weekday, start_time, end_time)
select d.id, w, '09:00', '17:00' from d, generate_series(1, 5) w;
