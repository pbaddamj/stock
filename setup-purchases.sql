-- AIs: Purchases stages – order placed (with optional delivery date) and received
-- Run once in Supabase: SQL Editor -> New query -> paste -> Run (safe to run again)
alter table public.tasks add column if not exists ordered_on    date;
alter table public.tasks add column if not exists delivery_date date;
alter table public.tasks add column if not exists received_on   date;
