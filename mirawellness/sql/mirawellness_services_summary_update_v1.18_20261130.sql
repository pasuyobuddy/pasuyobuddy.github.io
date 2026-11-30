-- =====================================================================
-- Mira Wellness - "Our Wellness Services" update v1.18 (2026-11-30)
--
-- What it does:
--   * For the home screen service cards: for each massage type, the lowest
--     price, its duration, how many therapists offer it and their average
--     rating (optionally only therapists who go to the chosen city).
--
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- =====================================================================

-- needed columns (added by v1.16 / v1.17; safe if they already exist)
alter table public.mb_massage_types add column if not exists image_url text not null default '';
alter table public.mb_therapists add column if not exists service_areas text[] not null default '{}';

create or replace function public.mb_type_summary(p_area text default null)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', mt.id, 'name', mt.name, 'description', mt.description, 'image_url', mt.image_url,
      'min_price', x.min_price, 'min_duration', x.min_dur, 'therapists', x.n, 'rating', x.rating)
    order by mt.sort, mt.name), '[]')
  from mb_massage_types mt
  join lateral (
    select min(s.price) as min_price,
           (array_agg(s.duration_min order by s.price, s.duration_min))[1] as min_dur,
           count(distinct th.id) as n,
           round(avg(th.rating_avg) filter (where th.rating_count > 0)::numeric, 1) as rating
    from mb_services s join mb_therapists th on th.id = s.therapist_id and th.status = 'approved'
    where s.type_id = mt.id and s.active
      and (p_area is null or p_area = '' or th.area = p_area or p_area = any(th.service_areas))
  ) x on true
  where mt.active and x.n > 0;
$$;

grant execute on function public.mb_type_summary(text) to anon, authenticated;

select case when exists (select 1 from pg_proc where proname = 'mb_type_summary') then 1 else 0 end as ok;
