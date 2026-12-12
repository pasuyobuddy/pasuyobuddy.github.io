-- Mira Wellness v1.44: "Therapists near me". Given the customer's pin, lists approved therapists that are within the
-- transportation limit, nearest first, with the distance rounded UP to a whole km (exact base locations are never shown) and the fee.
-- Safe to run more than once. Ends with ok = 1.

create or replace function public.mb_therapists_near(p_lat numeric, p_lng numeric, p_type int default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r jsonb;
begin
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then return '[]'::jsonb; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'display_name', x.display_name, 'photo_url', x.photo_url, 'area', x.area,
           'rating_avg', x.rating_avg, 'rating_count', x.rating_count, 'km', x.km, 'fee', x.fee) order by x.km, x.rating_avg desc nulls last, x.display_name), '[]'::jsonb)
    into r
  from (
    select th.id, th.display_name, th.photo_url, th.area, th.rating_avg, th.rating_count,
           ceil(mb_distance_m(th.base_lat, th.base_lng, p_lat, p_lng) / 1000.0)::int as km,
           mb_travel_fee(round(mb_distance_m(th.base_lat, th.base_lng, p_lat, p_lng) / 1000.0, 1)) as fee
    from mb_therapists th
    where th.status = 'approved' and th.base_lat is not null and th.base_lng is not null
      and exists (select 1 from mb_services s join mb_massage_types mt on mt.id = s.type_id and mt.active
                  where s.therapist_id = th.id and s.active and (p_type is null or s.type_id = p_type))
  ) x
  where x.fee is not null;   -- null fee = too far
  return r;
end $$;

-- visitors who are not logged in yet can also see this list (they only get rounded distances, never base locations)
revoke all on function public.mb_therapists_near(numeric, numeric, int) from public;
grant execute on function public.mb_therapists_near(numeric, numeric, int) to anon, authenticated;

select 1 as ok where exists (select 1 from pg_proc where proname = 'mb_therapists_near');
