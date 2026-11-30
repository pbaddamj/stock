-- AIs: rename the default category "General" to "Regular"
-- Run once in Supabase: SQL Editor -> New query -> paste -> Run (safe to run again)
do $$
begin
  if exists (select 1 from public.task_categories where name = 'Regular' and id <> 'general') then
    delete from public.task_categories where id = 'general';          -- a "Regular" event already exists: use it
  else
    update public.task_categories set name = 'Regular' where id = 'general' or lower(name) = 'general';
  end if;
end $$;
insert into public.task_categories (id, name) values ('general', 'Regular') on conflict do nothing;
update public.tasks set list_name = 'Regular' where coalesce(list_name, '') = '' or lower(list_name) = 'general';
alter table public.tasks alter column list_name set default 'Regular';
