-- Mira Wellness v1.43: a booking must have the customer's location when the therapist charges a transportation fee by distance
-- (the therapist has a base location and transportation fees are ON). Without it the booking is refused, so nobody can skip the fee.
-- Therapists with no base location (or fees OFF) are not affected. Safe to run more than once. Ends with ok = 1.

create or replace function public.mb_create_booking_v5(p_service bigint, p_start timestamptz, p_address text, p_area text, p_phone text,
                                                       p_notes text default '', p_payment text default 'cash', p_code text default '', p_addons bigint[] default null,
                                                       p_lat numeric default null, p_lng numeric default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r jsonb;
begin
  if coalesce((mb_travel_calc(p_service, p_lat, p_lng)->>'needs_gps')::boolean, false) then
    raise exception 'Please set your location on the map so we can calculate the transportation fee.';
  end if;
  perform set_config('mb.cust_lat', coalesce(p_lat::text, ''), true);
  perform set_config('mb.cust_lng', coalesce(p_lng::text, ''), true);
  r := mb_create_booking_v4(p_service, p_start, p_address, p_area, p_phone, p_notes, p_payment, p_code, p_addons);
  perform set_config('mb.cust_lat', '', true);
  perform set_config('mb.cust_lng', '', true);
  return r;
end $$;

revoke all on function public.mb_create_booking_v5(bigint, timestamptz, text, text, text, text, text, text, bigint[], numeric, numeric) from public, anon;
grant execute on function public.mb_create_booking_v5(bigint, timestamptz, text, text, text, text, text, text, bigint[], numeric, numeric) to authenticated;

select 1 as ok where exists (select 1 from pg_proc where proname = 'mb_create_booking_v5' and prosrc like '%transportation fee%');
