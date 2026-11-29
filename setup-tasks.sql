-- Shepherd & Dog "AIs" (action items) app – database setup
-- Run once in Supabase: SQL Editor -> New query -> paste all of this -> Run
-- Safe to run again; it does not touch the stock tables.

create table if not exists public.tasks (
  id          text primary key,
  title       text not null,
  details     text default '',
  owner       text default '',
  due_date    date,
  list_name   text default '',      -- e.g. "Christmas Day – 25 Dec", "General"
  section     text default '',      -- heading the task sat under on the page
  status      text not null default 'open',   -- open | doing | done
  priority    text default 'normal',          -- low | normal | high
  source      text default '',      -- where it came from: "Scan: IMG_123.jpg", "Typed in" …
  import_id   text,                 -- groups tasks added by one scan, so an import can be undone
  created_by  text default '',
  done_at     timestamptz,
  created_at  timestamptz default now(),
  updated_at  timestamptz default now()
);

create index if not exists tasks_owner_idx on public.tasks (owner);
create index if not exists tasks_list_idx  on public.tasks (list_name);

alter table public.tasks enable row level security;
drop policy if exists "staff full access" on public.tasks;
create policy "staff full access" on public.tasks for all to authenticated using (true) with check (true);
revoke all on public.tasks from anon;
grant select, insert, update, delete on public.tasks to authenticated;

-- Live updates between phones and laptops
do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='tasks') then
    alter publication supabase_realtime add table public.tasks;
  end if;
end $$;
