-- Shepherd & Dog drinks stock app – database setup
-- Run once in Supabase: SQL Editor -> New query -> paste all of this -> Run

create table if not exists public.items (
  id              text primary key,
  name            text not null,
  size            text default '',
  unit            text default '',
  category        text default '',
  default_case    int  default 1,
  serves_per_unit int  default 1,      -- 25ml measures per bottle for spirits, 1 for everything else
  sell_price      numeric(10,2) default 0,
  active          boolean default true,
  created_at      timestamptz default now(),
  updated_at      timestamptz default now()
);

create table if not exists public.orders (
  id             text primary key,
  po             text unique not null,
  order_date     date,
  supplier       text default '',
  notes          text default '',
  status         text not null default 'draft',   -- draft | ordered | received
  received_date  date,
  lines          jsonb not null default '[]',
  created_at     timestamptz default now(),
  updated_at     timestamptz default now()
);

create table if not exists public.stock (
  item_id     text primary key references public.items(id) on delete cascade,
  batches     jsonb not null default '[]',   -- one batch per purchase order, with qty left
  last        jsonb,
  updated_at  timestamptz default now()
);

create table if not exists public.usage (
  usage_date  date primary key,
  entries     jsonb not null default '{}',  -- per item: sold, staff, waste, sales value, cost
  updated_at  timestamptz default now()
);

-- Only signed-in staff can read or change anything
alter table public.items  enable row level security;
alter table public.orders enable row level security;
alter table public.stock  enable row level security;
alter table public.usage  enable row level security;

drop policy if exists "staff full access" on public.items;
drop policy if exists "staff full access" on public.orders;
drop policy if exists "staff full access" on public.stock;
drop policy if exists "staff full access" on public.usage;
create policy "staff full access" on public.items  for all to authenticated using (true) with check (true);
create policy "staff full access" on public.orders for all to authenticated using (true) with check (true);
create policy "staff full access" on public.stock  for all to authenticated using (true) with check (true);
create policy "staff full access" on public.usage  for all to authenticated using (true) with check (true);

revoke all on public.items, public.orders, public.stock, public.usage from anon;
grant select, insert, update, delete on public.items, public.orders, public.stock, public.usage to authenticated;

-- Live updates between phones and laptops
do $$
declare t text;
begin
  foreach t in array array['items','orders','stock','usage'] loop
    if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename=t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;
