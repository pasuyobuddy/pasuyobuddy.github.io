-- Mira Wellness v1.41: therapist can open the customer's exact map pin (only after they accepted the booking)
-- Safe to run more than once. Ends with ok = 1.

create or replace function public.mb_th_booking_pin(p_booking bigint)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); b record;
begin
  select bk.cust_lat, bk.cust_lng, bk.status into b
    from mb_bookings bk
   where bk.id = p_booking and bk.therapist_id = v_uid;
  if not found or b.cust_lat is null or b.cust_lng is null then return jsonb_build_object('has', false); end if;
  -- the exact pin is shown only once the booking is accepted and still going
  if b.status not in ('awaiting_payment','confirmed','on_the_way','in_progress') then return jsonb_build_object('has', false); end if;
  return jsonb_build_object('has', true, 'lat', b.cust_lat, 'lng', b.cust_lng);
end $$;

revoke all on function public.mb_th_booking_pin(bigint) from public, anon;
grant execute on function public.mb_th_booking_pin(bigint) to authenticated;

select 1 as ok where exists (select 1 from pg_proc where proname = 'mb_th_booking_pin');
