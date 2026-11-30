-- =====================================================================
-- Mira Wellness - therapist service areas update v1.17 (2026-11-30)
--
-- What it does:
--   * Therapists can tick the other cities they also go to (besides their
--     main city). Customers who filter by a city see every therapist who
--     goes there.
--   * The customer's city list shows only cities with therapists, with a count, e.g. Pasig (3).
--
-- How to run:
--   Supabase > SQL Editor > New query > paste ALL of this > Run.
--   Safe to run again. Ends with ok = 1.
-- =====================================================================

set lock_timeout = '15s';

alter table public.mb_therapists add column if not exists service_areas text[] not null default '{}';

-- customer list: a therapist shows up for their main city and every city they also go to
create or replace function public.mb_list_therapists(p_type int default null, p_gender text default null,
                                                     p_area text default null, p_sort text default 'rating')
returns jsonb language sql stable security definer set search_path = public as $$
  with t as (
    select th.*,
      (select min(price) from mb_services s join mb_massage_types mt on mt.id = s.type_id and mt.active
        where s.therapist_id = th.id and s.active and (p_type is null or s.type_id = p_type)) as min_price,
      (select coalesce(jsonb_agg(distinct mt.name), '[]') from mb_services s join mb_massage_types mt on mt.id = s.type_id and mt.active
        where s.therapist_id = th.id and s.active) as types
    from mb_therapists th
    where th.status = 'approved'
      and (p_gender is null or p_gender = '' or th.gender = p_gender)
      and (p_area is null or p_area = '' or th.area = p_area or p_area = any(th.service_areas))
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', id, 'display_name', display_name, 'gender', gender, 'area', area,
      'service_areas', to_jsonb(service_areas),
      'photo_url', photo_url, 'rating_avg', rating_avg, 'rating_count', rating_count,
      'experience_years', experience_years, 'min_price', min_price, 'types', types,
      'bio', left(bio, 140))
    order by
      case when p_area is not null and p_area <> '' and area = p_area then 0 else 1 end,
      case when p_sort = 'price' then min_price end asc nulls last,
      case when p_sort <> 'price' then rating_avg end desc nulls last,
      rating_count desc, display_name), '[]')
  from t where min_price is not null;
$$;

-- city list for customers: only cities with therapists, with how many (main city + other cities)
create or replace function public.mb_area_counts(p_type int default null, p_gender text default null)
returns jsonb language sql stable security definer set search_path = public as $$
  with th as (
    select t.id, t.area, t.service_areas from mb_therapists t
    where t.status = 'approved'
      and (p_gender is null or p_gender = '' or t.gender = p_gender)
      and exists (select 1 from mb_services s join mb_massage_types mt on mt.id = s.type_id and mt.active
                  where s.therapist_id = t.id and s.active and (p_type is null or s.type_id = p_type))
  ), a as (
    select id, area as city from th where area <> ''
    union
    select id, unnest(service_areas) from th
  )
  select jsonb_build_object(
    'total', (select count(*) from th),
    'areas', coalesce((select jsonb_agg(jsonb_build_object('area', city, 'n', n) order by city)
                       from (select city, count(distinct id) as n from a group by city) z), '[]'));
$$;

-- other cities of one therapist (for the therapist page)
create or replace function public.mb_therapist_service_areas(p_id uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(to_jsonb(service_areas), '[]') from mb_therapists
  where id = p_id and (status = 'approved' or id = auth.uid() or mb_is_admin());
$$;

-- therapist: read / save their other cities
create or replace function public.mb_my_service_areas()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login();
begin
  return coalesce((select to_jsonb(service_areas) from mb_therapists where id = v_uid), '[]');
end $$;

create or replace function public.mb_set_service_areas(p_areas text[])
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); v_main text; v_clean text[];
begin
  if not exists (select 1 from mb_therapists where id = v_uid) then raise exception 'Please complete your therapist application first.'; end if;
  select area into v_main from mb_therapists where id = v_uid;
  select coalesce(array_agg(distinct a order by a), '{}') into v_clean
  from unnest(coalesce(p_areas, '{}')) as a
  where length(trim(a)) between 2 and 40 and a is distinct from v_main;
  if cardinality(v_clean) > 17 then raise exception 'Please choose at most 17 cities.'; end if;
  update mb_therapists set service_areas = v_clean where id = v_uid;
  return to_jsonb(v_clean);
end $$;

grant execute on function public.mb_list_therapists(int, text, text, text) to anon, authenticated;
grant execute on function public.mb_therapist_service_areas(uuid) to anon, authenticated;
grant execute on function public.mb_area_counts(int, text) to anon, authenticated;
revoke all on function public.mb_my_service_areas() from public, anon;
grant execute on function public.mb_my_service_areas() to authenticated;
revoke all on function public.mb_set_service_areas(text[]) from public, anon;
grant execute on function public.mb_set_service_areas(text[]) to authenticated;

select case when
    exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'mb_therapists' and column_name = 'service_areas')
    and exists (select 1 from pg_proc where proname = 'mb_set_service_areas')
    and exists (select 1 from pg_proc where proname = 'mb_area_counts')
  then 1 else 0 end as ok;
