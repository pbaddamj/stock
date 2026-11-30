-- AIs: the default category is called "General".
-- Only needed if the "Regular" rename was run in Supabase – this puts the name back.
-- Run in Supabase: SQL Editor -> New query -> paste -> Run (safe to run again)
update public.task_categories set name = 'General' where id = 'general' and name = 'Regular';
update public.tasks set list_name = 'General' where coalesce(list_name, '') = '' or lower(list_name) = 'regular';
alter table public.tasks alter column list_name set default 'General';
