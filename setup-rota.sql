-- S&D Rota: shifts, clock in/out with breaks, hours approval and corrections, leave,
-- daily duties, hours reports, and pay (admins only).
-- Run once in Supabase: SQL Editor -> New query -> paste all of this -> Run
-- Needs setup-admin.sql (and setup-costs.sql / setup-features.sql) first. Safe to run again.
--
-- Who can do what is set per person on the S&D Admin page:
--   can_rota            Rota app: own shifts, clock in/out, breaks, own duties, own leave
--   rota_edit           build and publish the weekly rota
--   rota_duties         edit the daily duty list and (re)assign duties
--   rota_view_all       see everyone's hours and leave
--   rota_approve_hours  approve clocked hours
--   rota_correct_hours  correct clocked times (original + who + why are always kept)
--   rota_approve_leave  approve or decline leave
--   rota_reports        hours reports and exports
-- Pay (pay mode, hourly rates, salaries, wage cost, payouts) is ADMIN ONLY and has no switch.
-- It lives in its own locked tables (rota_pay, rota_payouts) that only admins can read.

-- 1. Switches on each team member -------------------------------------------------------
alter table public.team_members
  add column if not exists can_rota           boolean not null default false,
  add column if not exists rota_edit          boolean not null default false,
  add column if not exists rota_duties        boolean not null default false,
  add column if not exists rota_view_all      boolean not null default false,
  add column if not exists rota_approve_hours boolean not null default false,
  add column if not exists rota_correct_hours boolean not null default false,
  add column if not exists rota_approve_leave boolean not null default false,
  add column if not exists rota_reports       boolean not null default false;

-- a feature only works while the person also has Rota switched on
create or replace function public.rota_can(p text default 'use') returns boolean
  language sql stable security definer set search_path = public as $$
  select coalesce((select m.role = 'admin' or (m.can_rota and case p
      when 'use'      then true
      when 'edit'     then m.rota_edit
      when 'duties'   then m.rota_duties
      when 'view_all' then m.rota_view_all
      when 'approve'  then m.rota_approve_hours
      when 'correct'  then m.rota_correct_hours
      when 'leave'    then m.rota_approve_leave
      when 'reports'  then m.rota_reports
      -- see everyone's hours: needed to approve, correct or report on them
      when 'see_all'  then m.rota_view_all or m.rota_approve_hours or m.rota_correct_hours or m.rota_reports
      -- see everyone's leave: needed to plan the rota or approve leave
      when 'see_leave' then m.rota_view_all or m.rota_edit or m.rota_approve_leave
      else false end) from public.my_member() m), false)
$$;

create or replace function public.my_access() returns json
  language sql stable security definer set search_path = public as $$
  select json_build_object('member', m.id is not null, 'id', m.id, 'name', m.name, 'role', coalesce(m.role, ''),
                           'stock', coalesce(m.role = 'admin' or m.can_stock, false),
                           'tasks', coalesce(m.role = 'admin' or m.can_tasks, false),
                           'costs', coalesce(m.role = 'admin' or (m.can_stock and m.can_see_costs), false),
                           'rota',  coalesce(m.role = 'admin' or m.can_rota, false),
                           'rota_perms', json_build_object(
                              'edit',    coalesce(m.role = 'admin' or (m.can_rota and m.rota_edit), false),
                              'duties',  coalesce(m.role = 'admin' or (m.can_rota and m.rota_duties), false),
                              'view_all',coalesce(m.role = 'admin' or (m.can_rota and m.rota_view_all), false),
                              'approve', coalesce(m.role = 'admin' or (m.can_rota and m.rota_approve_hours), false),
                              'correct', coalesce(m.role = 'admin' or (m.can_rota and m.rota_correct_hours), false),
                              'leave',   coalesce(m.role = 'admin' or (m.can_rota and m.rota_approve_leave), false),
                              'reports', coalesce(m.role = 'admin' or (m.can_rota and m.rota_reports), false),
                              'pay',     coalesce(m.role = 'admin', false)))
  from (select 1) x left join public.my_member() m on true
$$;
revoke all on function public.rota_can(text) from public, anon;
grant execute on function public.rota_can(text), public.my_access() to authenticated;

-- anyone without Rota loses Rota's features
update public.team_members set rota_edit = false, rota_duties = false, rota_view_all = false,
  rota_approve_hours = false, rota_correct_hours = false, rota_approve_leave = false, rota_reports = false
  where not can_rota and (rota_edit or rota_duties or rota_view_all or rota_approve_hours
                          or rota_correct_hours or rota_approve_leave or rota_reports);

-- 2. Tables -----------------------------------------------------------------------------
create table if not exists public.rota_settings (
  id          int primary key default 1 check (id = 1),
  pub_lat     double precision,           -- set from the Rota app: "Set pub location = here"
  pub_lng     double precision,
  radius_m    int not null default 150,   -- clock-ins further away than this are flagged
  areas       text[] not null default array['Bar','Kitchen','Floor'],
  updated_at  timestamptz default now()
);
insert into public.rota_settings (id) values (1) on conflict do nothing;

create table if not exists public.rota_weeks (       -- a week (Monday) is published when staff can see it
  week_start    date primary key,
  published_at  timestamptz,
  published_by  text default ''
);

create table if not exists public.rota_shifts (
  id          text primary key default 's' || replace(gen_random_uuid()::text, '-', ''),
  member_id   text not null references public.team_members(id) on delete cascade,
  shift_date  date not null,
  start_time  time not null,
  end_time    time not null,               -- earlier than start = finishes after midnight
  area        text default '',
  note        text default '',
  created_at  timestamptz default now(),
  updated_at  timestamptz default now()
);
create index if not exists rota_shifts_date on public.rota_shifts (shift_date);

create table if not exists public.rota_time (       -- one row per clock-in
  id          text primary key default 't' || replace(gen_random_uuid()::text, '-', ''),
  member_id   text not null references public.team_members(id) on delete cascade,
  work_date   date not null,               -- UK date of the clock-in
  clock_in    timestamptz not null,
  clock_out   timestamptz,                 -- empty while on shift
  breaks      jsonb not null default '[]', -- [{"start": ts, "end": ts}]
  status      text not null default 'open',-- open | done | approved
  flags       text[] not null default '{}',-- away_in, away_out, no_location, no_shift, manual, long
  in_dist     int,                         -- metres from the pub when clocking in / out
  out_dist    int,
  orig_in     timestamptz,                 -- the times as first clocked (kept when corrected)
  orig_out    timestamptz,
  orig_breaks jsonb,
  edited_by   text default '',
  edited_at   timestamptz,
  approved_by text default '',
  approved_at timestamptz,
  created_at  timestamptz default now(),
  updated_at  timestamptz default now()
);
create index if not exists rota_time_date on public.rota_time (work_date);
create unique index if not exists rota_time_one_open on public.rota_time (member_id) where clock_out is null;

create table if not exists public.rota_time_log (   -- every correction, approval and removal
  id        bigint generated always as identity primary key,
  entry_id  text not null,
  member_id text,
  at        timestamptz default now(),
  by_name   text default '',
  action    text not null,                 -- correct | add | delete | approve | unapprove
  reason    text default '',
  before    jsonb,
  after     jsonb
);
create index if not exists rota_time_log_entry on public.rota_time_log (entry_id);

create table if not exists public.rota_leave (
  id          text primary key default 'l' || replace(gen_random_uuid()::text, '-', ''),
  member_id   text not null references public.team_members(id) on delete cascade,
  kind        text not null default 'leave',  -- leave (holiday, needs approval) | unavailable (just noted)
  start_date  date not null,
  end_date    date not null,
  from_time   time,                           -- optional: only part of the day
  to_time     time,
  note        text default '',
  status      text not null default 'pending',-- pending | approved | declined | noted
  decided_by  text default '',
  decided_at  timestamptz,
  created_at  timestamptz default now(),
  check (end_date >= start_date)
);
create index if not exists rota_leave_dates on public.rota_leave (start_date, end_date);

create table if not exists public.rota_duty_items (  -- the fixed daily list
  id          text primary key default 'd' || replace(gen_random_uuid()::text, '-', ''),
  title       text not null,
  area        text default '',             -- given to whoever works this area that day
  slot        text not null default 'day', -- open | day | close
  days        int[] not null default array[1,2,3,4,5,6,7],  -- 1 = Monday … 7 = Sunday
  sort        int not null default 0,
  active      boolean not null default true,
  created_at  timestamptz default now()
);

create table if not exists public.rota_duties (      -- one row per duty per day
  id          text primary key default 'a' || replace(gen_random_uuid()::text, '-', ''),
  duty_date   date not null,
  item_id     text references public.rota_duty_items(id) on delete set null,
  title       text not null,
  area        text default '',
  slot        text not null default 'day',
  sort        int not null default 0,
  member_id   text references public.team_members(id) on delete set null,
  done        boolean not null default false,
  done_at     timestamptz,
  done_by     text default '',
  note        text default '',
  created_at  timestamptz default now()
);
create unique index if not exists rota_duties_once on public.rota_duties (duty_date, item_id) where item_id is not null;

-- Pay: ADMIN ONLY ------------------------------------------------------------------------
create table if not exists public.rota_pay (
  member_id       text primary key references public.team_members(id) on delete cascade,
  pay_mode        text not null default 'hourly',   -- hourly | salary
  hourly_rate     numeric(10,2) not null default 0,
  annual_salary   numeric(12,2) not null default 0,
  pay_period      text not null default 'monthly',  -- weekly | fortnightly | monthly
  fortnight_start date,                             -- a Monday that starts one of their fortnights
  updated_at      timestamptz default now()
);
create table if not exists public.rota_payouts (     -- a pay period marked as paid (a snapshot)
  id            text primary key default 'p' || replace(gen_random_uuid()::text, '-', ''),
  member_id     text not null references public.team_members(id) on delete cascade,
  period_start  date not null,
  period_end    date not null,
  pay_mode      text not null,
  hours         numeric(8,2) not null default 0,
  rate          numeric(12,2) not null default 0,
  gross         numeric(12,2) not null default 0,
  note          text default '',
  paid_at       timestamptz default now(),
  paid_by       text default '',
  unique (member_id, period_start)
);

-- 3. Security rules ---------------------------------------------------------------------
alter table public.rota_settings   enable row level security;
alter table public.rota_weeks      enable row level security;
alter table public.rota_shifts     enable row level security;
alter table public.rota_time       enable row level security;
alter table public.rota_time_log   enable row level security;
alter table public.rota_leave      enable row level security;
alter table public.rota_duty_items enable row level security;
alter table public.rota_duties     enable row level security;
alter table public.rota_pay        enable row level security;
alter table public.rota_payouts    enable row level security;

revoke all on public.rota_settings, public.rota_weeks, public.rota_shifts, public.rota_time, public.rota_time_log,
  public.rota_leave, public.rota_duty_items, public.rota_duties, public.rota_pay, public.rota_payouts from anon;
grant select, insert, update, delete on public.rota_settings, public.rota_weeks, public.rota_shifts, public.rota_leave,
  public.rota_duty_items, public.rota_duties, public.rota_pay, public.rota_payouts to authenticated;
-- clock times are only ever changed through the functions below (server time, checks, history)
revoke insert, update, delete on public.rota_time, public.rota_time_log from authenticated;
grant select on public.rota_time, public.rota_time_log to authenticated;

do $$
declare t text;
begin
  foreach t in array array['rota_settings','rota_weeks','rota_shifts','rota_time','rota_time_log','rota_leave',
                           'rota_duty_items','rota_duties','rota_pay','rota_payouts'] loop
    execute format('drop policy if exists "rota read" on public.%I', t);
    execute format('drop policy if exists "rota write" on public.%I', t);
    execute format('drop policy if exists "rota insert" on public.%I', t);
    execute format('drop policy if exists "rota update" on public.%I', t);
    execute format('drop policy if exists "rota delete" on public.%I', t);
    execute format('drop policy if exists "admin only" on public.%I', t);
  end loop;
end $$;

create policy "rota read"  on public.rota_settings for select to authenticated using (public.rota_can());
create policy "rota write" on public.rota_settings for update to authenticated using (public.is_admin()) with check (public.is_admin());

create policy "rota read"  on public.rota_weeks for select to authenticated using (public.rota_can());
create policy "rota write" on public.rota_weeks for all to authenticated using (public.rota_can('edit')) with check (public.rota_can('edit'));

-- staff see published weeks; rota builders also see drafts
create policy "rota read"  on public.rota_shifts for select to authenticated using (
  public.rota_can('edit') or (public.rota_can() and exists (
    select 1 from public.rota_weeks w where w.week_start = date_trunc('week', rota_shifts.shift_date)::date and w.published_at is not null)));
create policy "rota write" on public.rota_shifts for all to authenticated using (public.rota_can('edit')) with check (public.rota_can('edit'));

create policy "rota read" on public.rota_time for select to authenticated using (
  public.rota_can('see_all') or (public.rota_can() and member_id = (select id from public.my_member())));
create policy "rota read" on public.rota_time_log for select to authenticated using (
  public.rota_can('see_all') or (public.rota_can() and member_id = (select id from public.my_member())));

create policy "rota read"   on public.rota_leave for select to authenticated using (
  public.rota_can('see_leave') or (public.rota_can() and member_id = (select id from public.my_member())));
create policy "rota insert" on public.rota_leave for insert to authenticated with check (
  public.rota_can('leave') or (public.rota_can() and member_id = (select id from public.my_member()) and status in ('pending','noted')));
create policy "rota delete" on public.rota_leave for delete to authenticated using (
  public.rota_can('leave') or (public.rota_can() and member_id = (select id from public.my_member()) and (status in ('pending','noted') or start_date > current_date)));

create policy "rota read"  on public.rota_duty_items for select to authenticated using (public.rota_can());
create policy "rota write" on public.rota_duty_items for all to authenticated using (public.rota_can('duties')) with check (public.rota_can('duties'));

create policy "rota read"  on public.rota_duties for select to authenticated using (public.rota_can());
create policy "rota write" on public.rota_duties for all to authenticated using (public.rota_can('duties')) with check (public.rota_can('duties'));

create policy "admin only" on public.rota_pay     for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "admin only" on public.rota_payouts for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- 4. Leave status is set by the database: holiday starts pending, unavailable is just noted -------
create or replace function public.rota_leave_status() returns trigger
  language plpgsql security definer set search_path = public as $$
begin
  if new.kind = 'unavailable' then new.status := 'noted';
  elsif not public.rota_can('leave') or new.status not in ('pending','approved','declined') then new.status := 'pending';
  end if;
  if new.status in ('approved','declined') then
    new.decided_by := coalesce((select name from public.my_member()), ''); new.decided_at := now();
  end if;
  return new;
end $$;
drop trigger if exists rota_leave_status on public.rota_leave;
create trigger rota_leave_status before insert on public.rota_leave for each row execute function public.rota_leave_status();

-- 5. Functions the app calls --------------------------------------------------------------
create or replace function public.rota_dist(lat double precision, lng double precision) returns int
  language sql stable security definer set search_path = public as $$
  select case when lat is null or lng is null or s.pub_lat is null then null else
    round(6371000 * 2 * asin(sqrt(power(sin(radians(lat - s.pub_lat) / 2), 2)
      + cos(radians(s.pub_lat)) * cos(radians(lat)) * power(sin(radians(lng - s.pub_lng) / 2), 2))))::int end
  from public.rota_settings s where s.id = 1
$$;

-- flags for a distance: not near the pub, or no location given (only once the pub location is set)
create or replace function public.rota_loc_flag(d int, side text) returns text
  language sql stable security definer set search_path = public as $$
  select case when s.pub_lat is null then null
              when d is null then 'no_location'
              when d > s.radius_m then 'away_' || side end
  from public.rota_settings s where s.id = 1
$$;

create or replace function public.rota_clock_in(p_lat double precision default null, p_lng double precision default null) returns public.rota_time
  language plpgsql security definer set search_path = public as $$
declare me public.team_members; r public.rota_time; d int; f text[] := '{}'; wd date := (now() at time zone 'Europe/London')::date;
begin
  if not public.rota_can() then raise exception 'No access to Rota'; end if;
  select * into me from public.my_member();
  if exists (select 1 from public.rota_time where member_id = me.id and clock_out is null) then raise exception 'You are already clocked in'; end if;
  d := public.rota_dist(p_lat, p_lng);
  if public.rota_loc_flag(d, 'in') is not null then f := f || public.rota_loc_flag(d, 'in'); end if;
  if not exists (select 1 from public.rota_shifts where member_id = me.id and shift_date = wd) then f := f || 'no_shift'::text; end if;
  insert into public.rota_time (member_id, work_date, clock_in, in_dist, flags, orig_in)
    values (me.id, wd, now(), d, f, now()) returning * into r;
  return r;
end $$;

create or replace function public.rota_break(p_action text) returns public.rota_time
  language plpgsql security definer set search_path = public as $$
declare me public.team_members; r public.rota_time; b jsonb; n int;
begin
  if not public.rota_can() then raise exception 'No access to Rota'; end if;
  select * into me from public.my_member();
  select * into r from public.rota_time where member_id = me.id and clock_out is null for update;
  if r.id is null then raise exception 'You are not clocked in'; end if;
  b := r.breaks; n := jsonb_array_length(b);
  if p_action = 'start' then
    if n > 0 and b -> (n - 1) ->> 'end' is null then return r; end if;          -- already on break
    b := b || jsonb_build_array(jsonb_build_object('start', now(), 'end', null));
  elsif p_action = 'end' then
    if n = 0 or b -> (n - 1) ->> 'end' is not null then return r; end if;       -- not on break
    b := jsonb_set(b, array[(n - 1)::text, 'end'], to_jsonb(now()));
  else raise exception 'Unknown break action';
  end if;
  update public.rota_time set breaks = b, orig_breaks = b, updated_at = now() where id = r.id returning * into r;
  return r;
end $$;

create or replace function public.rota_clock_out(p_lat double precision default null, p_lng double precision default null) returns public.rota_time
  language plpgsql security definer set search_path = public as $$
declare me public.team_members; r public.rota_time; b jsonb; n int; d int; f text[];
begin
  if not public.rota_can() then raise exception 'No access to Rota'; end if;
  select * into me from public.my_member();
  select * into r from public.rota_time where member_id = me.id and clock_out is null for update;
  if r.id is null then raise exception 'You are not clocked in'; end if;
  b := r.breaks; n := jsonb_array_length(b);
  if n > 0 and b -> (n - 1) ->> 'end' is null then b := jsonb_set(b, array[(n - 1)::text, 'end'], to_jsonb(now())); end if;
  d := public.rota_dist(p_lat, p_lng); f := r.flags;
  if public.rota_loc_flag(d, 'out') is not null and not (public.rota_loc_flag(d, 'out') = any(f)) then f := f || public.rota_loc_flag(d, 'out'); end if;
  if now() - r.clock_in > interval '14 hours' then f := f || 'long'::text; end if;
  update public.rota_time set clock_out = now(), orig_out = now(), breaks = b, orig_breaks = b, out_dist = d, flags = f,
    status = 'done', updated_at = now() where id = r.id returning * into r;
  return r;
end $$;

-- Manager / admin: correct an entry's times (or add a missing one when p_id is null)
create or replace function public.rota_correct(p_id text, p_member text, p_in timestamptz, p_out timestamptz,
                                               p_breaks jsonb, p_reason text) returns public.rota_time
  language plpgsql security definer set search_path = public as $$
declare me public.team_members; old public.rota_time; r public.rota_time;
begin
  if not public.rota_can('correct') then raise exception 'You do not have permission to correct hours'; end if;
  if coalesce(trim(p_reason), '') = '' then raise exception 'Please give a reason for the change'; end if;
  if p_in is null then raise exception 'Clock-in time is needed'; end if;
  if p_out is not null and p_out <= p_in then raise exception 'Clock-out must be after clock-in'; end if;
  if p_out is not null and p_out - p_in > interval '24 hours' then raise exception 'A shift can''t be longer than 24 hours'; end if;
  select * into me from public.my_member();
  if p_id is null then
    if not exists (select 1 from public.team_members where id = p_member) then raise exception 'Unknown team member'; end if;
    insert into public.rota_time (member_id, work_date, clock_in, clock_out, breaks, status, flags, edited_by, edited_at)
      values (p_member, (p_in at time zone 'Europe/London')::date, p_in, p_out, coalesce(p_breaks, '[]'),
              case when p_out is null then 'open' else 'done' end, array['manual'], me.name, now())
      returning * into r;
    insert into public.rota_time_log (entry_id, member_id, by_name, action, reason, after)
      values (r.id, r.member_id, me.name, 'add', p_reason, jsonb_build_object('in', r.clock_in, 'out', r.clock_out, 'breaks', r.breaks));
    return r;
  end if;
  select * into old from public.rota_time where id = p_id for update;
  if old.id is null then raise exception 'Entry not found'; end if;
  update public.rota_time set clock_in = p_in, clock_out = p_out, breaks = coalesce(p_breaks, '[]'),
      work_date = (p_in at time zone 'Europe/London')::date,
      status = case when p_out is null then 'open' else 'done' end,   -- changed hours need approving again
      approved_by = '', approved_at = null, edited_by = me.name, edited_at = now(), updated_at = now()
    where id = p_id returning * into r;
  insert into public.rota_time_log (entry_id, member_id, by_name, action, reason, before, after)
    values (r.id, r.member_id, me.name, 'correct', p_reason,
            jsonb_build_object('in', old.clock_in, 'out', old.clock_out, 'breaks', old.breaks),
            jsonb_build_object('in', r.clock_in, 'out', r.clock_out, 'breaks', r.breaks));
  return r;
end $$;

create or replace function public.rota_delete_entry(p_id text, p_reason text) returns void
  language plpgsql security definer set search_path = public as $$
declare me public.team_members; old public.rota_time;
begin
  select * into me from public.my_member();
  select * into old from public.rota_time where id = p_id;
  if old.id is null then return; end if;
  if old.is_test then
    -- test entries: anyone who can correct hours, or the person themselves, can delete them; no history kept
    if not (public.rota_can('correct') or (public.rota_can() and old.member_id = me.id)) then raise exception 'You do not have permission to remove this'; end if;
    delete from public.rota_time_log where entry_id = p_id;
    delete from public.rota_time where id = p_id;
    return;
  end if;
  if not public.rota_can('correct') then raise exception 'You do not have permission to correct hours'; end if;
  if coalesce(trim(p_reason), '') = '' then raise exception 'Please give a reason'; end if;
  insert into public.rota_time_log (entry_id, member_id, by_name, action, reason, before)
    values (old.id, old.member_id, me.name, 'delete', p_reason, to_jsonb(old));
  delete from public.rota_time where id = p_id;
end $$;

-- staff: undo a clock-in made by mistake (within 5 minutes, or any time for a test clock-in)
create or replace function public.rota_undo_clock_in() returns void
  language plpgsql security definer set search_path = public as $$
declare me public.team_members; r public.rota_time;
begin
  if not public.rota_can() then raise exception 'No access to Rota'; end if;
  select * into me from public.my_member();
  select * into r from public.rota_time where member_id = me.id and clock_out is null;
  if r.id is null then raise exception 'You are not clocked in'; end if;
  if not r.is_test and now() - r.clock_in > interval '5 minutes' then
    raise exception 'It is more than 5 minutes since you clocked in – clock out instead, or ask a manager to correct it';
  end if;
  if not r.is_test then
    insert into public.rota_time_log (entry_id, member_id, by_name, action, reason, before)
      values (r.id, r.member_id, me.name, 'delete', 'Clock-in undone by staff member', to_jsonb(r));
  end if;
  delete from public.rota_time where id = r.id;
end $$;

create or replace function public.rota_approve(p_ids text[], p_on boolean default true) returns int
  language plpgsql security definer set search_path = public as $$
declare me public.team_members; n int;
begin
  if not public.rota_can('approve') then raise exception 'You do not have permission to approve hours'; end if;
  select * into me from public.my_member();
  with u as (
    update public.rota_time set status = case when p_on then 'approved' else 'done' end,
        approved_by = case when p_on then me.name else '' end, approved_at = case when p_on then now() end, updated_at = now()
      where id = any(p_ids) and clock_out is not null and status = case when p_on then 'done' else 'approved' end
      returning id, member_id)
  , l as (insert into public.rota_time_log (entry_id, member_id, by_name, action)
            select id, member_id, me.name, case when p_on then 'approve' else 'unapprove' end from u returning 1)
  select count(*) into n from l;
  return n;
end $$;

create or replace function public.rota_decide_leave(p_id text, p_status text) returns void
  language plpgsql security definer set search_path = public as $$
begin
  if not public.rota_can('leave') then raise exception 'You do not have permission to approve leave'; end if;
  if p_status not in ('approved','declined','pending') then raise exception 'Unknown status'; end if;
  update public.rota_leave set status = p_status,
      decided_by = case when p_status = 'pending' then '' else coalesce((select name from public.my_member()), '') end,
      decided_at = case when p_status = 'pending' then null else now() end
    where id = p_id and kind = 'leave';
end $$;

-- the pub's location (admins) and the list of areas (rota builders)
create or replace function public.rota_set_location(p_lat double precision, p_lng double precision, p_radius int) returns void
  language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  update public.rota_settings set pub_lat = p_lat, pub_lng = p_lng, radius_m = greatest(30, coalesce(p_radius, 150)), updated_at = now() where id = 1;
end $$;
create or replace function public.rota_set_areas(p_areas text[]) returns void
  language plpgsql security definer set search_path = public as $$
begin
  if not (public.rota_can('edit') or public.rota_can('duties')) then raise exception 'No permission'; end if;
  update public.rota_settings set areas = (select coalesce(array_agg(distinct trim(a)), '{}') from unnest(p_areas) a where trim(a) <> ''),
    updated_at = now() where id = 1;
end $$;

-- Daily duties: create the day's list from the fixed duty items and give each one to whoever
-- works that area that day (opening duties -> earliest start, closing -> latest finish).
-- Safe to call many times; it only adds what is missing and fills in unassigned duties.
create or replace function public.rota_make_duties(p_date date) returns int
  language plpgsql security definer set search_path = public as $$
declare it record; who text; dow int := extract(isodow from p_date);
begin
  if not public.rota_can() then raise exception 'No access to Rota'; end if;
  for it in select * from public.rota_duty_items where active and dow = any(days) order by sort, title loop
    select s.member_id into who from public.rota_shifts s
      where s.shift_date = p_date and (coalesce(it.area, '') = '' or lower(s.area) = lower(it.area))
      order by case when it.slot = 'close'
                    then -(extract(epoch from s.end_time) + case when s.end_time <= s.start_time then 86400 else 0 end)
                    else extract(epoch from s.start_time) end
      limit 1;
    insert into public.rota_duties (duty_date, item_id, title, area, slot, sort, member_id)
      values (p_date, it.id, it.title, it.area, it.slot, it.sort, who)
      on conflict (duty_date, item_id) where item_id is not null
      do update set member_id = coalesce(public.rota_duties.member_id, excluded.member_id)
      where public.rota_duties.member_id is null and excluded.member_id is not null;
  end loop;
  return (select count(*) from public.rota_duties where duty_date = p_date);
end $$;

-- tick a duty: the person it is given to, or anyone with "Daily duties"
create or replace function public.rota_tick_duty(p_id text, p_done boolean, p_note text default null) returns public.rota_duties
  language plpgsql security definer set search_path = public as $$
declare me public.team_members; r public.rota_duties;
begin
  if not public.rota_can() then raise exception 'No access to Rota'; end if;
  select * into me from public.my_member();
  select * into r from public.rota_duties where id = p_id;
  if r.id is null then raise exception 'Duty not found'; end if;
  if not (public.rota_can('duties') or r.member_id = me.id or r.member_id is null) then raise exception 'This duty is given to someone else'; end if;
  update public.rota_duties set done = p_done, done_at = case when p_done then now() end,
      done_by = case when p_done then me.name else '' end, note = coalesce(p_note, note)
    where id = p_id returning * into r;
  return r;
end $$;

revoke all on function public.rota_dist(double precision, double precision), public.rota_loc_flag(int, text),
  public.rota_clock_in(double precision, double precision), public.rota_break(text), public.rota_clock_out(double precision, double precision),
  public.rota_correct(text, text, timestamptz, timestamptz, jsonb, text), public.rota_delete_entry(text, text),
  public.rota_approve(text[], boolean), public.rota_decide_leave(text, text), public.rota_set_location(double precision, double precision, int),
  public.rota_set_areas(text[]), public.rota_make_duties(date), public.rota_tick_duty(text, boolean, text) from public, anon;
grant execute on function public.rota_clock_in(double precision, double precision), public.rota_break(text),
  public.rota_clock_out(double precision, double precision), public.rota_correct(text, text, timestamptz, timestamptz, jsonb, text),
  public.rota_delete_entry(text, text), public.rota_approve(text[], boolean), public.rota_decide_leave(text, text),
  public.rota_set_location(double precision, double precision, int), public.rota_set_areas(text[]),
  public.rota_make_duties(date), public.rota_tick_duty(text, boolean, text) to authenticated;

create or replace function public.rota_mark_test() returns trigger
  language plpgsql security definer set search_path = public as $$
begin
  new.is_test := coalesce(new.is_test, false) or coalesce((select test_mode from public.rota_settings where id = 1), false);
  return new;
end $$;
-- 5b. Test mode ---------------------------------------------------------------------------
-- While an admin has test mode ON, everything new in Rota (clock-ins, shifts, leave, duties,
-- payouts) is marked as test. "Clear test data" deletes all of it in one go.
alter table public.rota_settings add column if not exists test_mode boolean not null default false;
do $$
declare t text;
begin
  foreach t in array array['rota_shifts','rota_time','rota_time_log','rota_leave','rota_duties','rota_payouts'] loop
    execute format('alter table public.%I add column if not exists is_test boolean not null default false', t);
    execute format('drop trigger if exists rota_mark_test on public.%I', t);
    execute format('create trigger rota_mark_test before insert on public.%I for each row execute function public.rota_mark_test()', t);
  end loop;
end $$;

create or replace function public.rota_set_test_mode(p_on boolean) returns void
  language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  update public.rota_settings set test_mode = p_on, updated_at = now() where id = 1;
end $$;

create or replace function public.rota_clear_test() returns json
  language plpgsql security definer set search_path = public as $$
declare a int; b int; c int; d int; e int;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  delete from public.rota_time_log where is_test or entry_id in (select id from public.rota_time where is_test);
  delete from public.rota_time    where is_test; get diagnostics a = row_count;
  delete from public.rota_shifts  where is_test; get diagnostics b = row_count;
  delete from public.rota_leave   where is_test; get diagnostics c = row_count;
  delete from public.rota_duties  where is_test; get diagnostics d = row_count;
  delete from public.rota_payouts where is_test; get diagnostics e = row_count;
  return json_build_object('clock_ins', a, 'shifts', b, 'leave', c, 'duties', d, 'payouts', e);
end $$;

revoke all on function public.rota_set_test_mode(boolean), public.rota_clear_test(), public.rota_undo_clock_in() from public, anon;
grant execute on function public.rota_set_test_mode(boolean), public.rota_clear_test(), public.rota_undo_clock_in() to authenticated;

-- 5c. Notifications -----------------------------------------------------------------------
-- Phone push + updates for Rota, through the same "notify" function as AIs (needs setup-notify.sql
-- and the notify function deployed). Staff are told when:
--   * a week's rota is published (their shifts for the week)
--   * one of their shifts is added, changed or cancelled in a week that is already published
--   * it is nearly time for their shift (reminder, default 2 hours before; set in Rota → Rota → ⚙)
--   * their leave is approved or declined
-- Managers who approve leave / build the rota are told when someone asks for leave or marks a day unavailable.
alter table public.rota_settings add column if not exists remind_before_mins int not null default 120;  -- 0 = no reminders
alter table public.rota_shifts   add column if not exists reminded_at timestamptz;

do $$
begin
  if to_regclass('public.notifications') is not null then
    alter table public.notifications add column if not exists url text;   -- where tapping it goes (Rota pages)
  end if;
end $$;

create or replace function public.rota_fmt_shift(d date, a time, b time, area text) returns text
  language sql immutable as $$
  select to_char(d, 'Dy FMDD Mon') || ' ' || to_char(a, 'HH24:MI') || '–' || to_char(b, 'HH24:MI') || case when coalesce(area, '') <> '' then ' ' || area else '' end
$$;

-- send one update to some team members (by id). Never fails the change that caused it.
create or replace function public.rota_notify(p_ids text[], p_kind text, p_title text, p_body text, p_url text default 'rota.html') returns void
  language plpgsql security definer set search_path = public as $$
declare ids bigint[]; actor text := coalesce((select name from public.my_member()), '');
begin
  if to_regclass('public.notifications') is null or p_ids is null then return; end if;
  if coalesce((select test_mode from public.rota_settings where id = 1), false) then p_title := '🧪 TEST · ' || p_title; end if;
  begin
    with ins as (
      insert into public.notifications (user_email, kind, title, body, actor, url)
      select distinct lower(t.email), p_kind, p_title, coalesce(p_body, ''), actor, p_url
      from public.team_members t
      where t.id = any(p_ids) and coalesce(t.email, '') <> '' and (t.role = 'admin' or t.can_rota)
        and lower(t.email) <> lower(coalesce(auth.jwt() ->> 'email', ''))   -- not to the person who did it
      returning id)
    select array_agg(id) into ids from ins;
    if ids is not null then
      perform net.http_post(
        url     := 'https://azxjduhdqhothzyypodw.supabase.co/functions/v1/notify',
        headers := '{"Content-Type":"application/json"}'::jsonb,
        body    := jsonb_build_object('mode', 'send', 'ids', to_jsonb(ids)));
    end if;
  exception when others then null;
  end;
end $$;
revoke all on function public.rota_notify(text[], text, text, text, text) from public, anon, authenticated;

-- people with a Rota feature switched on (admins always)
create or replace function public.rota_people_with(p text) returns text[]
  language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(id), '{}') from public.team_members m
  where m.role = 'admin' or (m.can_rota and case p when 'edit' then m.rota_edit when 'leave' then m.rota_approve_leave else false end)
$$;

-- a week is published -> each person on it gets their shifts
create or replace function public.rota_tg_week() returns trigger
  language plpgsql security definer set search_path = public as $$
declare r record;
begin
  if new.published_at is null or (tg_op = 'UPDATE' and old.published_at is not null) then return null; end if;
  for r in select member_id, count(*) n,
                  string_agg(public.rota_fmt_shift(shift_date, start_time, end_time, area), E'\n' order by shift_date, start_time) txt
             from public.rota_shifts where shift_date between new.week_start and new.week_start + 6 group by member_id loop
    perform public.rota_notify(array[r.member_id], 'rota_week',
      '📅 Rota for w/c ' || to_char(new.week_start, 'FMDD Mon') || ' is out',
      'You have ' || r.n || ' shift' || case when r.n = 1 then '' else 's' end || E':\n' || r.txt,
      'rota.html?tab=rota&week=' || new.week_start);
  end loop;
  return null;
end $$;
drop trigger if exists rota_week_notify on public.rota_weeks;
create trigger rota_week_notify after insert or update of published_at on public.rota_weeks
  for each row execute function public.rota_tg_week();

-- a shift changes in a published week (today or later) -> tell the person
create or replace function public.rota_tg_shift() returns trigger
  language plpgsql security definer set search_path = public as $$
declare td date := (now() at time zone 'Europe/London')::date;
  pub_new boolean := tg_op <> 'DELETE' and exists (select 1 from public.rota_weeks w where w.week_start = date_trunc('week', new.shift_date)::date and w.published_at is not null);
  pub_old boolean := tg_op <> 'INSERT' and exists (select 1 from public.rota_weeks w where w.week_start = date_trunc('week', old.shift_date)::date and w.published_at is not null);
begin
  if tg_op = 'INSERT' then
    if pub_new and new.shift_date >= td then
      perform public.rota_notify(array[new.member_id], 'rota_shift', '📅 New shift', public.rota_fmt_shift(new.shift_date, new.start_time, new.end_time, new.area), 'rota.html?tab=today');
    end if;
  elsif tg_op = 'DELETE' then
    if pub_old and old.shift_date >= td then
      perform public.rota_notify(array[old.member_id], 'rota_shift', '❌ Shift cancelled', public.rota_fmt_shift(old.shift_date, old.start_time, old.end_time, old.area), 'rota.html?tab=today');
    end if;
  elsif (new.member_id, new.shift_date, new.start_time, new.end_time, coalesce(new.area, '')) is distinct from (old.member_id, old.shift_date, old.start_time, old.end_time, coalesce(old.area, '')) then
    if new.member_id <> old.member_id then
      if pub_old and old.shift_date >= td then perform public.rota_notify(array[old.member_id], 'rota_shift', '❌ Shift cancelled', public.rota_fmt_shift(old.shift_date, old.start_time, old.end_time, old.area), 'rota.html?tab=today'); end if;
      if pub_new and new.shift_date >= td then perform public.rota_notify(array[new.member_id], 'rota_shift', '📅 New shift', public.rota_fmt_shift(new.shift_date, new.start_time, new.end_time, new.area), 'rota.html?tab=today'); end if;
    elsif (pub_new or pub_old) and greatest(new.shift_date, old.shift_date) >= td then
      perform public.rota_notify(array[new.member_id], 'rota_shift', '🔄 Shift changed',
        public.rota_fmt_shift(new.shift_date, new.start_time, new.end_time, new.area) || E'\n(was ' || public.rota_fmt_shift(old.shift_date, old.start_time, old.end_time, old.area) || ')', 'rota.html?tab=today');
    end if;
  end if;
  return null;
end $$;
drop trigger if exists rota_shift_notify on public.rota_shifts;
create trigger rota_shift_notify after insert or update or delete on public.rota_shifts
  for each row execute function public.rota_tg_shift();
-- a moved shift gets a new reminder
create or replace function public.rota_tg_shift_reset() returns trigger
  language plpgsql as $$
begin
  if new.shift_date <> old.shift_date or new.start_time <> old.start_time then new.reminded_at := null; end if;
  return new;
end $$;
drop trigger if exists rota_shift_reset on public.rota_shifts;
create trigger rota_shift_reset before update on public.rota_shifts for each row execute function public.rota_tg_shift_reset();

-- leave asked / unavailable added -> managers; leave decided -> the person
create or replace function public.rota_tg_leave() returns trigger
  language plpgsql security definer set search_path = public as $$
declare who text := coalesce((select name from public.team_members where id = new.member_id), 'Someone');
  dates text := case when new.start_date = new.end_date then to_char(new.start_date, 'Dy FMDD Mon')
                     else to_char(new.start_date, 'Dy FMDD Mon') || ' – ' || to_char(new.end_date, 'Dy FMDD Mon') end;
  clash text;
begin
  select string_agg(public.rota_fmt_shift(shift_date, start_time, end_time, area), ', ' order by shift_date) into clash
    from public.rota_shifts where member_id = new.member_id and shift_date between new.start_date and new.end_date;
  if tg_op = 'INSERT' then
    if new.kind = 'leave' and new.status = 'pending' then
      perform public.rota_notify(public.rota_people_with('leave'), 'rota_leave', '🌴 Leave request: ' || who,
        dates || case when coalesce(new.note, '') <> '' then ' · ' || new.note else '' end || case when clash is not null then E'\n⚠ On the rota: ' || clash else '' end,
        'rota.html?tab=leave');
    elsif new.kind = 'unavailable' then
      perform public.rota_notify(public.rota_people_with('edit'), 'rota_leave', '⛔ ' || who || ' is unavailable',
        dates || case when new.from_time is not null then ' ' || to_char(new.from_time, 'HH24:MI') || '–' || to_char(new.to_time, 'HH24:MI') else '' end
        || case when coalesce(new.note, '') <> '' then ' · ' || new.note else '' end || case when clash is not null then E'\n⚠ Already on the rota: ' || clash else '' end,
        'rota.html?tab=rota&week=' || date_trunc('week', new.start_date)::date);
    end if;
  elsif new.kind = 'leave' and new.status is distinct from old.status and new.status in ('approved', 'declined') then
    perform public.rota_notify(array[new.member_id], 'rota_leave',
      case when new.status = 'approved' then '✅ Leave approved' else '❌ Leave declined' end, dates, 'rota.html?tab=leave');
  end if;
  return null;
end $$;
drop trigger if exists rota_leave_notify on public.rota_leave;
create trigger rota_leave_notify after insert or update of status on public.rota_leave
  for each row execute function public.rota_tg_leave();

-- reminder before each shift (run every 10 minutes by the schedule below)
create or replace function public.rota_shift_reminders() returns int
  language plpgsql security definer set search_path = public as $$
declare r record; n int := 0; lead int := coalesce((select remind_before_mins from public.rota_settings where id = 1), 120);
begin
  if lead <= 0 then return 0; end if;
  for r in
    select s.*, ((s.shift_date + s.start_time) at time zone 'Europe/London') as starts
    from public.rota_shifts s
    join public.rota_weeks w on w.week_start = date_trunc('week', s.shift_date)::date and w.published_at is not null
    where s.reminded_at is null
      and s.shift_date between (now() at time zone 'Europe/London')::date - 1 and (now() at time zone 'Europe/London')::date + 1
      and ((s.shift_date + s.start_time) at time zone 'Europe/London') between now() and now() + make_interval(mins => lead)
      and not exists (select 1 from public.rota_time t where t.member_id = s.member_id and t.clock_out is null)
      and not exists (select 1 from public.rota_leave l where l.member_id = s.member_id and l.kind = 'leave' and l.status = 'approved'
                        and s.shift_date between l.start_date and l.end_date)
  loop
    update public.rota_shifts set reminded_at = now() where id = r.id;
    perform public.rota_notify(array[r.member_id], 'rota_remind', '⏰ Shift today at ' || to_char(r.start_time, 'HH24:MI'),
      public.rota_fmt_shift(r.shift_date, r.start_time, r.end_time, r.area) || ' – remember to clock in when you arrive', 'rota.html?tab=today');
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function public.rota_shift_reminders() from public, anon, authenticated;

create or replace function public.rota_set_reminder(p_mins int) returns void
  language plpgsql security definer set search_path = public as $$
begin
  if not public.rota_can('edit') then raise exception 'No permission'; end if;
  update public.rota_settings set remind_before_mins = greatest(0, least(coalesce(p_mins, 120), 720)), updated_at = now() where id = 1;
end $$;
revoke all on function public.rota_set_reminder(int) from public, anon;
grant execute on function public.rota_set_reminder(int) to authenticated;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.schedule('rota-shift-reminders', '*/10 * * * *', 'select public.rota_shift_reminders()');
exception when others then raise notice 'Shift reminders schedule not set up: %', sqlerrm;
end $$;

-- 6. Live updates ---------------------------------------------------------------------------
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['rota_weeks','rota_shifts','rota_time','rota_leave','rota_duty_items','rota_duties','rota_settings'] loop
      if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;

-- 7. Done: who has Rota? -----------------------------------------------------------------------
select name, role, can_rota, rota_edit, rota_duties, rota_approve_hours, rota_correct_hours, rota_approve_leave, rota_reports
  from public.team_members order by role, name;
