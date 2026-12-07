-- S&D Stock: lock cost prices so only admins (and people given "Cost prices") can see them.
-- Run once in Supabase: SQL Editor -> New query -> paste all of this -> Run
-- Needs setup-admin.sql first. Safe to run again.
-- If Rota is set up (setup-rota.sql), run setup-rota.sql again after this, so the app list includes Rota.
--
-- How it works: cost prices are moved out of orders, stock and daily sales into three
-- locked tables (order_costs, stock_costs, usage_costs). Whenever anyone saves, the database
-- moves any prices into the locked tables and works out costs itself, so staff never receive them.
-- A backup copy of orders, stock and usage is made first (backup_*_costs tables).

-- 0. Backup (first run only) ------------------------------------------------------------
do $$
begin
  if not exists (select 1 from information_schema.tables where table_schema='public' and table_name='backup_orders_costs') then
    create table public.backup_orders_costs as select * from public.orders;
    create table public.backup_stock_costs  as select * from public.stock;
    create table public.backup_usage_costs  as select * from public.usage;
    alter table public.backup_orders_costs enable row level security;
    alter table public.backup_stock_costs  enable row level security;
    alter table public.backup_usage_costs  enable row level security;
  end if;
end $$;

-- 1. Who may see costs ------------------------------------------------------------------
alter table public.team_members add column if not exists can_see_costs boolean not null default false;

create or replace function public.can_see_costs() returns boolean
  language sql stable security definer set search_path = public as $$
  select coalesce((select role = 'admin' or (can_stock and can_see_costs) from public.my_member()), false)
$$;
create or replace function public.my_access() returns json
  language sql stable security definer set search_path = public as $$
  select json_build_object('member', m.id is not null, 'name', m.name, 'role', coalesce(m.role, ''),
                           'stock', coalesce(m.role = 'admin' or m.can_stock, false),
                           'tasks', coalesce(m.role = 'admin' or m.can_tasks, false),
                           'costs', coalesce(m.role = 'admin' or (m.can_stock and m.can_see_costs), false))
  from (select 1) x left join public.my_member() m on true
$$;
revoke all on function public.can_see_costs() from public, anon;
grant execute on function public.can_see_costs(), public.my_access() to authenticated;

-- 2. Locked cost tables -----------------------------------------------------------------
create table if not exists public.order_costs (
  order_id   text primary key,
  lines      jsonb not null default '{}',     -- itemId -> {caseCost, unitCost, rCaseCost, rUnitCost}
  updated_at timestamptz default now()
);
create table if not exists public.stock_costs (
  item_id    text primary key references public.items(id) on delete cascade,
  batches    jsonb not null default '{}',     -- batchId -> unit cost
  last       jsonb,                           -- {caseSize, caseCost} of the last purchase
  updated_at timestamptz default now()
);
create table if not exists public.usage_costs (
  usage_date date primary key,
  entries    jsonb not null default '{}',     -- itemId -> {soldCost, staffCost, wasteCost}
  updated_at timestamptz default now()
);
do $$
declare t text;
begin
  foreach t in array array['order_costs','stock_costs','usage_costs'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "cost access" on public.%I', t);
    execute format('create policy "cost access" on public.%I for all to authenticated using (public.can_see_costs()) with check (public.can_see_costs())', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated, service_role', t);
    if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename=t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- 3. Cost of the last purchase of an item (used when a cost isn't known) -----------------
create or replace function public.last_unit_cost(p_item text) returns numeric
  language sql stable security definer set search_path = public as $$
  select coalesce(
    (select (last->>'caseCost')::numeric / nullif(coalesce((last->>'caseSize')::numeric, 1), 0)
       from public.stock_costs where item_id = p_item and last ? 'caseCost'),
    (select avg(v.value::numeric) from public.stock_costs s, jsonb_each_text(s.batches) v where s.item_id = p_item),
    0)
$$;
revoke all on function public.last_unit_cost(text) from public, anon, authenticated;

-- 4. Orders: move prices into order_costs ------------------------------------------------
create or replace function public.tg_orders_costs() returns trigger
  language plpgsql security definer set search_path = public as $$
declare e jsonb; k text; c jsonb; incoming jsonb := '{}'; clean jsonb := '[]'; cur jsonb; idx bigint;
begin
  if new.lines is null or jsonb_typeof(new.lines) <> 'array' then return new; end if;
  for e in select x from jsonb_array_elements(new.lines) with ordinality t(x, n) order by n loop
    c := jsonb_strip_nulls(jsonb_build_object('caseCost', e->'caseCost', 'unitCost', e->'unitCost',
                                              'rCaseCost', e->'rCaseCost', 'rUnitCost', e->'rUnitCost'));
    if c <> '{}'::jsonb and (e->>'itemId') is not null then incoming := incoming || jsonb_build_object(e->>'itemId', c); end if;
    clean := clean || jsonb_build_array(e - 'caseCost' - 'unitCost' - 'rCaseCost' - 'rUnitCost');
  end loop;
  new.lines := clean;
  select lines into cur from public.order_costs where order_id = new.id;
  cur := coalesce(cur, '{}');
  for k in select jsonb_object_keys(incoming) loop
    cur := jsonb_set(cur, array[k], coalesce(cur->k, '{}') || (incoming->k));
  end loop;
  -- received by someone who can't see costs: use the order's cost, else the last purchase cost
  if new.status = 'received' then
    for e in select x from jsonb_array_elements(new.lines) x loop
      k := e->>'itemId';
      if k is not null and (cur->k->'rUnitCost') is null then
        cur := jsonb_set(cur, array[k], coalesce(cur->k, '{}') || jsonb_build_object(
          'rUnitCost', round(coalesce((cur->k->>'unitCost')::numeric, public.last_unit_cost(k)), 4),
          'rCaseCost', round(coalesce((cur->k->>'caseCost')::numeric, public.last_unit_cost(k) * coalesce((e->>'caseSize')::numeric, 1)), 4)));
      end if;
    end loop;
  end if;
  if cur <> '{}'::jsonb then
    insert into public.order_costs (order_id, lines, updated_at) values (new.id, cur, now())
    on conflict (order_id) do update set lines = excluded.lines, updated_at = now();
  end if;
  -- an admin corrected the invoice cost of a received order: correct its stock batches too
  if new.status = 'received' then
    for e, idx in select x, i - 1 from jsonb_array_elements(new.lines) with ordinality t(x, i) loop
      k := e->>'itemId';
      if k is not null and jsonb_typeof(incoming->k->'rUnitCost') = 'number' then
        update public.stock_costs set batches = jsonb_set(batches, array[new.id || '-' || idx], incoming->k->'rUnitCost'), updated_at = now()
          where item_id = k and batches ? (new.id || '-' || idx);
      end if;
    end loop;
  end if;
  return new;
end $$;
create or replace function public.tg_orders_costs_del() returns trigger
  language plpgsql security definer set search_path = public as $$
begin delete from public.order_costs where order_id = old.id; return old; end $$;

drop trigger if exists orders_costs on public.orders;
create trigger orders_costs before insert or update on public.orders for each row execute function public.tg_orders_costs();
drop trigger if exists orders_costs_del on public.orders;
create trigger orders_costs_del after delete on public.orders for each row execute function public.tg_orders_costs_del();

-- 5. Stock: move batch costs into stock_costs --------------------------------------------
create or replace function public.tg_stock_costs() returns trigger
  language plpgsql security definer set search_path = public as $$
declare b jsonb; bid text; clean jsonb := '[]'; cb jsonb; cl jsonb; cost numeric;
begin
  select batches, last into cb, cl from public.stock_costs where item_id = new.item_id;
  cb := coalesce(cb, '{}');
  if new.batches is not null and jsonb_typeof(new.batches) = 'array' then
    for b in select x from jsonb_array_elements(new.batches) with ordinality t(x, n) order by n loop
      bid := b->>'id';
      if bid is not null then
        if jsonb_typeof(b->'unitCost') = 'number' then
          cb := cb || jsonb_build_object(bid, b->'unitCost');
        elsif not (cb ? bid) then
          cost := null;
          if (b->>'orderId') is not null then
            select coalesce((lines->new.item_id->>'rUnitCost')::numeric, (lines->new.item_id->>'unitCost')::numeric)
              into cost from public.order_costs where order_id = b->>'orderId';
          end if;
          cb := cb || jsonb_build_object(bid, round(coalesce(cost, public.last_unit_cost(new.item_id)), 4));
        end if;
      end if;
      clean := clean || jsonb_build_array(b - 'unitCost');
    end loop;
    new.batches := clean;
  end if;
  if new.last is not null and jsonb_typeof(new.last) = 'object' and jsonb_typeof(new.last->'caseCost') = 'number' then
    cl := jsonb_build_object('caseSize', new.last->'caseSize', 'caseCost', new.last->'caseCost');
  end if;
  if new.last is not null and jsonb_typeof(new.last) = 'object' then new.last := new.last - 'caseCost'; end if;
  insert into public.stock_costs (item_id, batches, last, updated_at) values (new.item_id, cb, cl, now())
  on conflict (item_id) do update set batches = excluded.batches, last = coalesce(excluded.last, public.stock_costs.last), updated_at = now();
  return new;
end $$;
drop trigger if exists stock_costs on public.stock;
create trigger stock_costs before insert or update on public.stock for each row execute function public.tg_stock_costs();

-- 6. Daily sales: work out cost of sold / staff / waste into usage_costs ------------------
create or replace function public.tg_usage_costs() returns trigger
  language plpgsql security definer set search_path = public as $$
declare r record; e jsonb; a jsonb; cleanE jsonb := '{}'; cleanA jsonb; costs jsonb := '{}';
        sc jsonb; tq numeric; tc numeric; c numeric; q numeric; av numeric; sp numeric;
begin
  if new.entries is null or jsonb_typeof(new.entries) <> 'object' then return new; end if;
  for r in select key, value from jsonb_each(new.entries) loop
    e := r.value;
    select batches into sc from public.stock_costs where item_id = r.key;
    sc := coalesce(sc, '{}');
    tq := 0; tc := 0; cleanA := '[]';
    if jsonb_typeof(e->'alloc') = 'array' then
      for a in select x from jsonb_array_elements(e->'alloc') x loop
        q := coalesce((a->>'q')::numeric, 0);
        c := case when jsonb_typeof(a->'c') = 'number' then (a->>'c')::numeric
                  when (a->>'b') is not null and sc ? (a->>'b') then (sc->>(a->>'b'))::numeric
                  else public.last_unit_cost(r.key) end;
        tq := tq + q; tc := tc + q * coalesce(c, 0);
        cleanA := cleanA || jsonb_build_array(a - 'c');
      end loop;
    end if;
    av := case when tq > 0 then tc / tq else 0 end;
    sp := greatest(coalesce((e->>'spu')::numeric, 1), 1);
    costs := costs || jsonb_build_object(r.key, jsonb_build_object(
      'soldCost',  round(av * coalesce((e->>'sold')::numeric, 0)  / sp, 4),
      'staffCost', round(av * coalesce((e->>'staff')::numeric, 0) / sp, 4),
      'wasteCost', round(av * coalesce((e->>'waste')::numeric, 0) / sp, 4)));
    cleanE := cleanE || jsonb_build_object(r.key,
      (e - 'soldCost' - 'staffCost' - 'wasteCost') ||
      case when jsonb_typeof(e->'alloc') = 'array' then jsonb_build_object('alloc', cleanA) else '{}'::jsonb end);
  end loop;
  new.entries := cleanE;
  insert into public.usage_costs (usage_date, entries, updated_at) values (new.usage_date, costs, now())
  on conflict (usage_date) do update set entries = public.usage_costs.entries || excluded.entries, updated_at = now();
  return new;
end $$;
drop trigger if exists usage_costs on public.usage;
create trigger usage_costs before insert or update on public.usage for each row execute function public.tg_usage_costs();

-- 7. Move existing prices into the locked tables (the triggers do the work) -------------
update public.orders set lines = lines;
update public.stock  set batches = batches;
update public.usage  set entries = entries;

-- 8. Check: costs now stored separately -------------------------------------------------
select (select count(*) from public.order_costs) as orders_with_costs,
       (select count(*) from public.stock_costs) as items_with_costs,
       (select count(*) from public.usage_costs) as days_with_costs;
