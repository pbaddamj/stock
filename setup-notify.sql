-- AIs notifications: in-app updates (🔔) + phone push when tasks are added, reassigned or change status.
-- Run once in Supabase: SQL Editor -> New query -> paste all of this -> Run (choose "Run and enable RLS" if asked).
-- Deploy the "notify" edge function first (Verify JWT OFF). Safe to run again.

create extension if not exists pg_net;

-- 1. Tables ------------------------------------------------------------------------------
create table if not exists public.notifications (
  id          bigserial primary key,
  user_email  text not null,
  task_id     text,
  kind        text,              -- new | owner | status
  title       text not null,
  body        text default '',
  actor       text default '',
  created_at  timestamptz default now(),
  read_at     timestamptz,
  pushed_at   timestamptz
);
create index if not exists notifications_user_idx on public.notifications (lower(user_email), created_at desc);

create table if not exists public.notif_prefs (   -- each person's own choices; no row = defaults
  email         text primary key,
  assigned      boolean not null default true,    -- a task is given to me
  my_changes    boolean not null default true,    -- status changes on my tasks
  new_tasks     boolean not null default false,   -- every new task
  purchases     boolean not null default false,   -- anything in Purchases
  all_activity  boolean not null default false,   -- everything (admins default to this)
  created       boolean not null default true,    -- changes to tasks I created
  updated_at    timestamptz default now()
);

create table if not exists public.push_subs (     -- phones / browsers that receive push
  endpoint    text primary key,
  email       text not null,
  p256dh      text not null,
  auth        text not null,
  device      text default '',
  created_at  timestamptz default now()
);

create table if not exists public.push_config (   -- server-only: push keys (created automatically)
  id          text primary key,
  value       jsonb not null
);

alter table public.notif_prefs add column if not exists created boolean not null default true;

-- 2. Security rules: everyone only sees their own -----------------------------------------
alter table public.notifications enable row level security;
alter table public.notif_prefs  enable row level security;
alter table public.push_subs    enable row level security;
alter table public.push_config  enable row level security;   -- no policies: only the server can read it

drop policy if exists "own notifications" on public.notifications;
create policy "own notifications" on public.notifications for select to authenticated using (lower(user_email) = lower(coalesce(auth.jwt() ->> 'email', '')));
drop policy if exists "own notifications update" on public.notifications;
create policy "own notifications update" on public.notifications for update to authenticated using (lower(user_email) = lower(coalesce(auth.jwt() ->> 'email', ''))) with check (lower(user_email) = lower(coalesce(auth.jwt() ->> 'email', '')));
drop policy if exists "own notifications delete" on public.notifications;
create policy "own notifications delete" on public.notifications for delete to authenticated using (lower(user_email) = lower(coalesce(auth.jwt() ->> 'email', '')));

drop policy if exists "own prefs" on public.notif_prefs;
create policy "own prefs" on public.notif_prefs for all to authenticated using (lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''))) with check (lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')));
drop policy if exists "own devices" on public.push_subs;
create policy "own devices" on public.push_subs for all to authenticated using (lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''))) with check (lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')));

revoke all on public.notifications, public.notif_prefs, public.push_subs, public.push_config from anon;
revoke all on public.push_config from authenticated;
grant select, update, delete on public.notifications to authenticated;
grant select, insert, update, delete on public.notif_prefs, public.push_subs to authenticated;
grant select, insert, update, delete on public.notifications, public.notif_prefs, public.push_subs, public.push_config to service_role;
grant usage, select on sequence public.notifications_id_seq to service_role;
grant select on public.team_members, public.tasks to service_role;

do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='notifications') then
    alter publication supabase_realtime add table public.notifications;
  end if;
end $$;

-- 3. Who gets told what --------------------------------------------------------------------
create or replace function public.task_status_label(s text, list text) returns text
  language sql immutable as $$
  select case when lower(coalesce(list, '')) in ('purchases', 'purchase')
              then case s when 'open' then 'To buy' when 'doing' then 'Ordered' when 'done' then 'Received' else s end
              else case s when 'open' then 'To do' when 'doing' then 'In progress' when 'done' then 'Done' else s end end
$$;

create or replace function public.notify_events(evs jsonb, actor_email text) returns void
  language plpgsql security definer set search_path = public as $$
declare actor text; ids bigint[];
begin
  if evs is null or jsonb_array_length(evs) = 0 then return; end if;
  actor_email := lower(coalesce(actor_email, ''));
  select name into actor from public.team_members where email <> '' and lower(email) = actor_email limit 1;
  actor := coalesce(actor, nullif(split_part(actor_email, '@', 1), ''), 'Someone');

  with e as (
    select * from jsonb_to_recordset(evs) as x(task_id text, title text, owner text, list_name text, status text, kind text, old_status text, old_owner text, created_by text)
  ), m as (
    select t.email, t.name,
           coalesce(p.assigned, true) as assigned, coalesce(p.my_changes, true) as my_changes,
           coalesce(p.new_tasks, false) as new_tasks, coalesce(p.purchases, false) as purchases,
           coalesce(p.all_activity, t.role = 'admin') as all_activity, coalesce(p.created, true) as created
    from public.team_members t left join public.notif_prefs p on lower(p.email) = lower(t.email)
    where coalesce(t.email, '') <> '' and (t.role = 'admin' or t.can_tasks) and lower(t.email) <> actor_email
  ), r as (
    select m.email, e.*,
           (coalesce(e.owner, '') <> '' and regexp_replace(lower(e.owner), '[^a-z0-9]', '', 'g') = regexp_replace(lower(m.name), '[^a-z0-9]', '', 'g')) as mine,
           (coalesce(e.created_by, '') <> '' and lower(e.created_by) = lower(m.email)) as made
    from e cross join m
  ), pick as (
    select * from r
    where (mine and ((r.kind in ('new', 'owner') and (select assigned from m where m.email = r.email))
                  or (r.kind = 'status' and (select my_changes from m where m.email = r.email))))
       or (made and r.kind in ('owner', 'status') and (select created from m where m.email = r.email))
       or (select all_activity from m where m.email = r.email)
       or (r.kind = 'new' and (select new_tasks from m where m.email = r.email))
       or (lower(coalesce(r.list_name, '')) in ('purchases', 'purchase') and (select purchases from m where m.email = r.email))
  ), ins as (
    insert into public.notifications (user_email, task_id, kind, title, body, actor)
    select lower(email), task_id, kind,
      case kind
        when 'new'   then case when mine then '📌 New task for you' when lower(coalesce(list_name,'')) in ('purchases','purchase') then '🛒 New purchase' else '🆕 New task' end
        when 'owner' then case when mine then '👤 Assigned to you' when made then '👤 Your task has a new owner' else '👤 New owner' end
        else case when lower(coalesce(list_name,'')) in ('purchases','purchase') then
               case status when 'doing' then case when made and not mine then '📦 Your purchase was ordered' else '📦 Ordered' end
                           when 'done'  then case when made and not mine then '✅ Your purchase was received' else '✅ Received' end
                           else '🛒 Purchase update' end
             else case status when 'done' then case when made and not mine then '✅ Your task is done' else '✅ Task done' end
                              else case when made and not mine then '🔄 Your task was updated' else '🔄 Task update' end end end
      end,
      title ||
      case kind
        when 'new'   then case when coalesce(owner, '') <> '' and not mine then ' · for ' || owner else '' end
        when 'owner' then case when mine then '' else ' → ' || owner end
        else ': ' || public.task_status_label(old_status, list_name) || ' → ' || public.task_status_label(status, list_name)
      end || ' · by ' || actor,
      actor
    from pick
    returning id
  )
  select array_agg(id) into ids from ins;

  -- tidy up old updates
  delete from public.notifications where created_at < now() - interval '60 days';

  -- phone push (never let a push problem stop the task from saving)
  if ids is not null then
    begin
      perform net.http_post(
        url     := 'https://azxjduhdqhothzyypodw.supabase.co/functions/v1/notify',
        headers := '{"Content-Type":"application/json"}'::jsonb,
        body    := jsonb_build_object('mode', 'send', 'ids', to_jsonb(ids)));
    exception when others then null;
    end;
  end if;
end $$;
revoke all on function public.notify_events(jsonb, text) from public, anon, authenticated;

create or replace function public.tg_tasks_notify_ins() returns trigger
  language plpgsql security definer set search_path = public as $$
begin
  perform public.notify_events(
    (select jsonb_agg(jsonb_build_object('task_id', id, 'title', title, 'owner', owner, 'list_name', list_name, 'status', status, 'kind', 'new', 'created_by', created_by)) from new_rows),
    auth.jwt() ->> 'email');
  return null;
end $$;

create or replace function public.tg_tasks_notify_upd() returns trigger
  language plpgsql security definer set search_path = public as $$
begin
  perform public.notify_events((
    select jsonb_agg(x) from (
      select jsonb_build_object('task_id', n.id, 'title', n.title, 'owner', n.owner, 'list_name', n.list_name, 'status', n.status,
                                'kind', 'owner', 'old_owner', o.owner, 'created_by', n.created_by) as x
        from new_rows n join old_rows o on o.id = n.id
        where coalesce(n.owner, '') <> coalesce(o.owner, '') and coalesce(n.owner, '') <> ''
      union all
      select jsonb_build_object('task_id', n.id, 'title', n.title, 'owner', n.owner, 'list_name', n.list_name, 'status', n.status,
                                'kind', 'status', 'old_status', o.status, 'created_by', n.created_by)
        from new_rows n join old_rows o on o.id = n.id
        where n.status is distinct from o.status
    ) s), auth.jwt() ->> 'email');
  return null;
end $$;

drop trigger if exists tasks_notify_ins on public.tasks;
create trigger tasks_notify_ins after insert on public.tasks referencing new table as new_rows
  for each statement execute function public.tg_tasks_notify_ins();
drop trigger if exists tasks_notify_upd on public.tasks;
create trigger tasks_notify_upd after update on public.tasks referencing old table as old_rows new table as new_rows
  for each statement execute function public.tg_tasks_notify_upd();
