-- AIs app: event categories (General + your events)
-- Run once in Supabase: SQL Editor -> New query -> paste all of this -> Run

create table if not exists public.task_categories (
  id          text primary key,
  name        text not null unique,
  event_date  date,
  archived    boolean default false,
  created_at  timestamptz default now(),
  updated_at  timestamptz default now()
);

alter table public.task_categories enable row level security;
drop policy if exists "staff full access" on public.task_categories;
create policy "staff full access" on public.task_categories for all to authenticated using (true) with check (true);
revoke all on public.task_categories from anon;
grant select, insert, update, delete on public.task_categories to authenticated;

-- General is the default category
insert into public.task_categories (id, name) values ('general', 'General') on conflict do nothing;

-- Existing tasks without a category go into General; existing list names become events
update public.tasks set list_name = 'General' where coalesce(list_name, '') = '';
alter table public.tasks alter column list_name set default 'General';
insert into public.task_categories (id, name)
  select 'c_' || md5(list_name), list_name from (select distinct list_name from public.tasks where list_name <> '') x
  on conflict do nothing;

do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='task_categories') then
    alter publication supabase_realtime add table public.task_categories;
  end if;
end $$;
