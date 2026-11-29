-- AIs app: team members (WhatsApp / email) and daily WhatsApp reminders
-- Run once in Supabase: SQL Editor -> New query -> paste all of this -> Run
-- Do this AFTER deploying the "reminders" edge function.

create table if not exists public.team_members (
  id             text primary key,
  name           text not null,
  phone          text default '',   -- WhatsApp number in international format, e.g. +447700900123
  email          text default '',
  callmebot_key  text default '',   -- the key CallMeBot sends this person when they activate it
  created_at     timestamptz default now(),
  updated_at     timestamptz default now()
);
alter table public.team_members enable row level security;
drop policy if exists "staff full access" on public.team_members;
create policy "staff full access" on public.team_members for all to authenticated using (true) with check (true);
revoke all on public.team_members from anon;
grant select, insert, update, delete on public.team_members to authenticated;
-- the daily reminder job runs on the server and needs to read the team and update tasks
grant select on public.team_members to service_role;
grant select, update on public.tasks to service_role;

-- Remember which reminders were sent, so nobody is reminded twice for the same due date
alter table public.tasks add column if not exists reminded_due date;
alter table public.tasks add column if not exists last_reminded_at timestamptz;

do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='team_members') then
    alter publication supabase_realtime add table public.team_members;
  end if;
end $$;

-- Daily job: every morning at 09:00 UK winter time (10:00 in summer) send "due tomorrow" reminders
create extension if not exists pg_cron;
create extension if not exists pg_net;
select cron.schedule(
  'ais-daily-reminders',
  '0 9 * * *',
  $$ select net.http_post(
       url     := 'https://azxjduhdqhothzyypodw.supabase.co/functions/v1/reminders',
       headers := '{"Content-Type":"application/json"}'::jsonb,
       body    := '{"mode":"daily"}'::jsonb
     ); $$
);
