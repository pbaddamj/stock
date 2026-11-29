-- AIs app: sub-tasks (stored with each task)
-- Run once in Supabase: SQL Editor -> New query -> paste -> Run
alter table public.tasks add column if not exists subtasks jsonb not null default '[]';
