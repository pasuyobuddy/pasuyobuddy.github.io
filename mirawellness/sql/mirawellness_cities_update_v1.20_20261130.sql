-- =====================================================================
-- Mira Wellness - countries & cities managed by the admin v1.20 (2026-11-30)
--
-- What it does:
--   * Countries (with ON/OFF), regions (e.g. Metro Manila, Cebu) and cities (with ON/OFF and order) are stored
--     in the database instead of inside the app.
--   * Starts with the Philippines and the 17 Metro Manila cities (same as before).
--   * Admin > Settings > Countries & cities: add, rename, hide/show, reorder, delete.
--     Renaming a city also updates the therapists and customers who use it.
--     A city can only be deleted when nobody uses it (otherwise hide it).
--   * City names are unique (across all countries).
--   * A therapist whose city is missing can request it ("My city is not listed");
--     it is added switched OFF and the admin approves it (switch ON).
--
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- =====================================================================

create table if not exists public.mb_countries (
  code        text primary key,               -- e.g. PH, IN
  name        text not null,
  flag        text not null default '',
  active      boolean not null default true,
  sort        int not null default 0,
  created_at  timestamptz not null default now()
);
create table if not exists public.mb_cities (
  id          serial primary key,
  country     text not null references public.mb_countries(code) on update cascade,
  name        text not null,
  active      boolean not null default true,
  sort        int not null default 0,
  created_at  timestamptz not null default now()
);
alter table public.mb_cities add column if not exists region text not null default 'Metro Manila';
alter table public.mb_cities add column if not exists requested_by uuid references public.mb_profiles(id) on delete set null;
create unique index if not exists mb_cities_name on public.mb_cities (lower(name));
alter table public.mb_countries enable row level security;
alter table public.mb_cities enable row level security;
revoke all on public.mb_countries, public.mb_cities from public, anon, authenticated;

-- starting data (only added when missing)
insert into public.mb_countries (code, name, flag, active, sort) values ('PH', 'Philippines', '🇵🇭', true, 1)
  on conflict (code) do nothing;
insert into public.mb_cities (country, name, sort)
select 'PH', c.name, c.n from unnest(array['Caloocan','Las Piñas','Makati','Malabon','Mandaluyong','Manila','Marikina','Muntinlupa',
  'Navotas','Parañaque','Pasay','Pasig','Pateros','Quezon City','San Juan','Taguig','Valenzuela']) with ordinality as c(name, n)
where not exists (select 1 from public.mb_cities x where lower(x.name) = lower(c.name));

-- 1. For the app (anyone): active countries and their active cities --------
create or replace function public.mb_cities_list()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'countries', (select coalesce(jsonb_agg(jsonb_build_object('code', code, 'name', name, 'flag', flag) order by sort, name), '[]')
                  from mb_countries where active),
    'cities', (select coalesce(jsonb_agg(jsonb_build_object('name', x.name, 'country', x.country, 'region', x.region) order by x.csort, x.rsort, x.region, x.sort, x.name), '[]')
               from (select ci.*, co.sort as csort, min(ci.sort) over (partition by ci.country, ci.region) as rsort
                     from mb_cities ci join mb_countries co on co.code = ci.country where ci.active and co.active) x));
$$;

-- 2. Admin: everything, with how many therapists / customers use each city -----
create or replace function public.mb_admin_cities()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return jsonb_build_object(
    'countries', (select coalesce(jsonb_agg(jsonb_build_object('code', code, 'name', name, 'flag', flag, 'active', active, 'sort', sort) order by sort, name), '[]') from mb_countries),
    'cities', (select coalesce(jsonb_agg(jsonb_build_object('id', ci.id, 'name', ci.name, 'country', ci.country, 'region', ci.region, 'active', ci.active, 'sort', ci.sort,
        'therapists', (select count(*) from mb_therapists t where t.area = ci.name or ci.name = any(coalesce(t.service_areas, '{}'))),
        'customers', (select count(*) from mb_profiles p where p.area = ci.name),
        'requested_by', (select coalesce(nullif(t.display_name,''), p.full_name) from mb_profiles p left join mb_therapists t on t.id = p.id where p.id = ci.requested_by))
        order by ci.active, ci.country, ci.sort, ci.name), '[]') from mb_cities ci));
end $$;

create or replace function public.mb_admin_save_country(p_code text, p_name text, p_flag text, p_active boolean, p_sort int default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_code text := upper(trim(coalesce(p_code,'')));
begin
  perform mb_require_admin();
  if v_code !~ '^[A-Z]{2}$' then raise exception 'Country code must be 2 letters, e.g. PH or IN.'; end if;
  if length(trim(coalesce(p_name,''))) < 2 then raise exception 'Please enter the country name.'; end if;
  insert into mb_countries (code, name, flag, active, sort)
  values (v_code, left(trim(p_name),60), left(coalesce(p_flag,''),8), coalesce(p_active, false),
          coalesce(p_sort, (select coalesce(max(sort),0)+1 from mb_countries)))
  on conflict (code) do update set name = excluded.name, flag = excluded.flag, active = excluded.active,
    sort = coalesce(p_sort, mb_countries.sort);
  if not exists (select 1 from mb_countries where active) then
    raise exception 'At least one country must stay ON.';
  end if;
  return mb_admin_cities();
end $$;

drop function if exists public.mb_admin_save_city(int, text, text, boolean, int);
create or replace function public.mb_admin_save_city(p_id int, p_country text, p_region text, p_name text, p_active boolean, p_sort int default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_name text := regexp_replace(trim(coalesce(p_name,'')), '\s+', ' ', 'g'); v_old text;
        v_region text := left(regexp_replace(trim(coalesce(p_region,'')), '\s+', ' ', 'g'), 60);
begin
  perform mb_require_admin();
  if length(v_region) < 2 then raise exception 'Please enter the region (e.g. Metro Manila, Cebu).'; end if;
  if length(v_name) < 2 then raise exception 'Please enter the city name.'; end if;
  if not exists (select 1 from mb_countries where code = upper(p_country)) then raise exception 'Unknown country.'; end if;
  if exists (select 1 from mb_cities where lower(name) = lower(v_name) and id is distinct from p_id) then
    raise exception '% already exists.', v_name;
  end if;
  if p_id is null then
    insert into mb_cities (country, region, name, active, sort)
    values (upper(p_country), v_region, left(v_name,60), coalesce(p_active,true),
            coalesce(p_sort, (select coalesce(max(sort),0)+1 from mb_cities where country = upper(p_country))));
  else
    select name into v_old from mb_cities where id = p_id;
    if not found then raise exception 'City not found.'; end if;
    -- a therapist's requested city switched ON: tell them
    perform mb_notify(ci.requested_by, v_name || ' was added ✅', 'You can now choose ' || v_name || ' in your profile.', 'therapist.html#profile')
      from mb_cities ci where ci.id = p_id and not ci.active and coalesce(p_active,false) and ci.requested_by is not null;
    update mb_cities set country = upper(p_country), region = v_region, name = left(v_name,60), active = coalesce(p_active, active),
           sort = coalesce(p_sort, sort) where id = p_id;
    if v_old <> left(v_name,60) then      -- rename: move everyone to the new name
      update mb_therapists set area = left(v_name,60) where area = v_old;
      update mb_therapists set service_areas = array_replace(service_areas, v_old, left(v_name,60)) where v_old = any(coalesce(service_areas,'{}'));
      perform set_config('mb.profile_edit', 'admin', true);
      update mb_profiles set area = left(v_name,60) where area = v_old;
      perform set_config('mb.profile_edit', '', true);
      update mb_places set area = left(v_name,60) where area = v_old;
    end if;
  end if;
  return mb_admin_cities();
end $$;

create or replace function public.mb_admin_delete_city(p_id int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_name text;
begin
  perform mb_require_admin();
  select name into v_name from mb_cities where id = p_id;
  if not found then return mb_admin_cities(); end if;
  if exists (select 1 from mb_therapists t where t.area = v_name or v_name = any(coalesce(t.service_areas,'{}')))
     or exists (select 1 from mb_profiles where area = v_name) then
    raise exception '% is used by therapists or customers. Hide it instead (switch it OFF).', v_name;
  end if;
  delete from mb_cities where id = p_id;
  return mb_admin_cities();
end $$;

create or replace function public.mb_admin_delete_country(p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  if exists (select 1 from mb_cities where country = upper(p_code)) then
    raise exception 'Delete or move this country''s cities first.';
  end if;
  delete from mb_countries where code = upper(p_code);
  if not exists (select 1 from mb_countries where active) then raise exception 'At least one country must stay ON.'; end if;
  return mb_admin_cities();
end $$;

-- 3. Therapist: my city is not listed -> added OFF, admin approves ----------------
drop function if exists public.mb_request_city(text, text);
create or replace function public.mb_request_city(p_name text, p_region text default '', p_country text default 'PH')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile(); v_name text := regexp_replace(trim(coalesce(p_name,'')), '\s+', ' ', 'g'); c mb_cities; v_who text;
begin
  if length(v_name) < 3 then raise exception 'Please type the city name.'; end if;
  select * into c from mb_cities where lower(name) = lower(v_name);
  if found then return jsonb_build_object('name', c.name, 'active', c.active, 'existing', true); end if;
  if (select count(*) from mb_cities where requested_by = v_uid and not active) >= 3 then
    raise exception 'You already asked for 3 cities. Please wait for the admin.';
  end if;
  v_name := initcap(left(v_name, 60));
  insert into mb_cities (country, region, name, active, sort, requested_by)
  values (coalesce((select code from mb_countries where code = upper(p_country)), 'PH'),
          coalesce(nullif(left(initcap(trim(coalesce(p_region,''))),60),''), 'Other'), v_name, false,
          (select coalesce(max(sort),0)+1 from mb_cities), v_uid);
  select coalesce(nullif(t.display_name,''), p.full_name, 'A therapist') into v_who from mb_profiles p left join mb_therapists t on t.id = p.id where p.id = v_uid;
  perform mb_notify(a.user_id, 'New city request: ' || v_name, v_who || ' asks to add ' || v_name || coalesce(' (' || nullif(trim(p_region),'') || ')', '') || '. Approve it in Settings > Countries & cities.', 'admin.html#settings')
    from mb_admins a;
  return jsonb_build_object('name', v_name, 'active', false, 'existing', false);
end $$;

-- 4. Permissions ------------------------------------------------------------------
grant execute on function public.mb_cities_list() to anon, authenticated;
revoke all on function public.mb_request_city(text, text, text) from public, anon;
grant execute on function public.mb_request_city(text, text, text) to authenticated;
revoke all on function public.mb_admin_cities() from public, anon;
grant execute on function public.mb_admin_cities() to authenticated;
revoke all on function public.mb_admin_save_country(text, text, text, boolean, int) from public, anon;
grant execute on function public.mb_admin_save_country(text, text, text, boolean, int) to authenticated;
revoke all on function public.mb_admin_save_city(int, text, text, text, boolean, int) from public, anon;
grant execute on function public.mb_admin_save_city(int, text, text, text, boolean, int) to authenticated;
revoke all on function public.mb_admin_delete_city(int) from public, anon;
grant execute on function public.mb_admin_delete_city(int) to authenticated;
revoke all on function public.mb_admin_delete_country(text) from public, anon;
grant execute on function public.mb_admin_delete_country(text) to authenticated;

select case when (select count(*) from mb_cities) >= 1 and exists (select 1 from pg_proc where proname = 'mb_cities_list') then 1 else 0 end as ok;
