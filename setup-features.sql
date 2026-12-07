-- S&D: features belong to their app. A feature (e.g. Stock's "Cost prices") only works
-- while the person also has that app switched on.
-- Run once in Supabase: SQL Editor -> New query -> paste -> Run (safe to run again)
-- If Rota is set up (setup-rota.sql), run setup-rota.sql again after this, so the app list includes Rota.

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
-- tidy up: anyone without Stock loses Stock's features
update public.team_members set can_see_costs = false where not can_stock and can_see_costs;
