-- S&D admin mode: roles and per-app access (Stock / AIs), enforced by the database.
-- Run once in Supabase: SQL Editor -> New query -> paste all of this -> Run
-- Safe to run again. Needs setup.sql, setup-tasks.sql, setup-events.sql and setup-team.sql first.
--
-- On the first run:
--   * everyone who can log in today is added to the team with access to BOTH apps
--   * the very first login ever created becomes the admin
-- The last line shows who the admin is.

-- 1. Role and app access on each team member -------------------------------------------
do $$
begin
  if not exists (select 1 from information_schema.columns
                 where table_schema='public' and table_name='team_members' and column_name='role') then
    alter table public.team_members
      add column role      text    not null default 'staff',   -- admin | staff
      add column can_stock boolean not null default false,
      add column can_tasks boolean not null default true;

    -- existing logins become team members with both apps
    insert into public.team_members (id, name, email, can_stock, can_tasks)
      select 'm_' || replace(u.id::text, '-', ''), initcap(split_part(u.email, '@', 1)), u.email, true, true
      from auth.users u
      where u.email is not null
        and not exists (select 1 from public.team_members t where lower(t.email) = lower(u.email));
    update public.team_members t set can_stock = true, can_tasks = true
      from auth.users u where lower(t.email) = lower(u.email);

    -- the first account ever created becomes admin
    update public.team_members set role = 'admin'
      where lower(email) = (select lower(email) from auth.users where email is not null order by created_at limit 1);
  end if;
end $$;

-- one email = one person: if an email is on more than one entry, keep the most complete
-- entry (admin, then with WhatsApp number / CallMeBot key, then oldest) and clear it on the others
with ranked as (
  select id, row_number() over (
           partition by lower(email)
           order by (role = 'admin') desc, (coalesce(phone,'') <> '') desc, (coalesce(callmebot_key,'') <> '') desc, created_at
         ) as rn
  from public.team_members where coalesce(email,'') <> ''
)
update public.team_members set email = '', role = 'staff'
  where id in (select id from ranked where rn > 1);

create unique index if not exists team_members_email_uq on public.team_members (lower(email)) where email <> '';

-- 2. Helper functions used by the security rules and the apps ---------------------------
create or replace function public.my_member() returns public.team_members
  language sql stable security definer set search_path = public as $$
  select * from public.team_members
  where email <> '' and lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''))
  limit 1
$$;
create or replace function public.is_admin() returns boolean
  language sql stable security definer set search_path = public as $$
  select coalesce((select role = 'admin' from public.my_member()), false)
$$;
create or replace function public.can_stock() returns boolean
  language sql stable security definer set search_path = public as $$
  select coalesce((select role = 'admin' or can_stock from public.my_member()), false)
$$;
create or replace function public.can_tasks() returns boolean
  language sql stable security definer set search_path = public as $$
  select coalesce((select role = 'admin' or can_tasks from public.my_member()), false)
$$;
create or replace function public.my_access() returns json
  language sql stable security definer set search_path = public as $$
  select json_build_object('member', m.id is not null, 'name', m.name, 'role', coalesce(m.role, ''),
                           'stock', coalesce(m.role = 'admin' or m.can_stock, false),
                           'tasks', coalesce(m.role = 'admin' or m.can_tasks, false))
  from (select 1) x left join public.my_member() m on true
$$;
revoke all on function public.my_member(), public.is_admin(), public.can_stock(), public.can_tasks(), public.my_access() from public, anon;
grant execute on function public.my_member(), public.is_admin(), public.can_stock(), public.can_tasks(), public.my_access() to authenticated;

-- 3. Security rules: who can use which tables ------------------------------------------
-- Stock app tables
drop policy if exists "staff full access" on public.items;
drop policy if exists "staff full access" on public.orders;
drop policy if exists "staff full access" on public.stock;
drop policy if exists "staff full access" on public.usage;
drop policy if exists "stock access" on public.items;
drop policy if exists "stock access" on public.orders;
drop policy if exists "stock access" on public.stock;
drop policy if exists "stock access" on public.usage;
create policy "stock access" on public.items  for all to authenticated using (public.can_stock()) with check (public.can_stock());
create policy "stock access" on public.orders for all to authenticated using (public.can_stock()) with check (public.can_stock());
create policy "stock access" on public.stock  for all to authenticated using (public.can_stock()) with check (public.can_stock());
create policy "stock access" on public.usage  for all to authenticated using (public.can_stock()) with check (public.can_stock());

-- AIs app tables
drop policy if exists "staff full access" on public.tasks;
drop policy if exists "staff full access" on public.task_categories;
drop policy if exists "tasks access" on public.tasks;
drop policy if exists "tasks access" on public.task_categories;
create policy "tasks access" on public.tasks           for all to authenticated using (public.can_tasks()) with check (public.can_tasks());
create policy "tasks access" on public.task_categories for all to authenticated using (public.can_tasks()) with check (public.can_tasks());

-- Team: every team member can see the team; only admins can change it
drop policy if exists "staff full access" on public.team_members;
drop policy if exists "team read" on public.team_members;
drop policy if exists "team admin write" on public.team_members;
drop policy if exists "team admin update" on public.team_members;
drop policy if exists "team admin delete" on public.team_members;
create policy "team read"         on public.team_members for select to authenticated using (public.my_member() is not null);
create policy "team admin write"  on public.team_members for insert to authenticated with check (public.is_admin());
create policy "team admin update" on public.team_members for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "team admin delete" on public.team_members for delete to authenticated using (public.is_admin());

-- Server jobs (daily reminders, admin tools) need to read the team and tasks
grant select, insert, update, delete on public.team_members to service_role;
grant select, update on public.tasks to service_role;

-- 4. Who is admin? ---------------------------------------------------------------------
select name, email, role, can_stock, can_tasks from public.team_members order by role, name;
