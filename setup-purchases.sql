-- AIs: Purchases – To buy (items) -> Ordered (placed/cancelled, delivery) -> Received (date, by, notes)
-- Run once in Supabase: SQL Editor -> New query -> paste -> Run (safe to run again)
alter table public.tasks add column if not exists ordered_on    date;
alter table public.tasks add column if not exists delivery_date date;
alter table public.tasks add column if not exists received_on   date;
alter table public.tasks add column if not exists purchase      jsonb;   -- items, order (placed/cancelled, supplier, ref), receipt (date, by, notes)
