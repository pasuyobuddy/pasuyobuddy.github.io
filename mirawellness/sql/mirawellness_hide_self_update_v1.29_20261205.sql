-- =====================================================================
-- Mira Wellness - hide my own therapist profile from my own customer lists v1.29 (2026-12-05)
-- A therapist who also uses the customer side no longer sees themselves in the therapist
-- list, the city counts or the price range (they could never book themselves anyway).
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- =====================================================================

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
    where th.status = 'approved' and th.id is distinct from auth.uid() and mb_th_open(th.id)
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

create or replace function public.mb_area_counts(p_type int default null, p_gender text default null)
returns jsonb language sql stable security definer set search_path = public as $$
  with th as (
    select t.id, t.area, t.service_areas from mb_therapists t
    where t.status = 'approved' and t.id is distinct from auth.uid()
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

create or replace function public.mb_price_range(p_type int, p_duration int, p_area text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('min', min(s.price), 'max', max(s.price), 'n', count(distinct t.id))
  from mb_therapists t join mb_services s on s.therapist_id = t.id and s.active and s.type_id = p_type and s.duration_min = p_duration
  where t.status = 'approved' and t.id is distinct from auth.uid() and mb_th_open(t.id) and (t.area = p_area or p_area = any(t.service_areas));
$$;

grant execute on function public.mb_list_therapists(int, text, text, text) to anon, authenticated;
grant execute on function public.mb_area_counts(int, text) to anon, authenticated;
grant execute on function public.mb_price_range(int, int, text) to anon, authenticated;

select case when (select pg_get_functiondef(p.oid) like '%distinct from auth.uid()%' from pg_proc p where p.proname = 'mb_list_therapists')
             and (select pg_get_functiondef(p.oid) like '%distinct from auth.uid()%' from pg_proc p where p.proname = 'mb_area_counts') then 1 else 0 end as ok;
