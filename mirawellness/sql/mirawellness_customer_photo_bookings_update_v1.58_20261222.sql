-- Mira Wellness v1.58: the therapist (and the spa, and the admin) sees the customer's photo on open bookings.
-- Safe to run more than once. Adds one read-only function; changes nothing else.
-- Only for bookings that are not cancelled or declined (same privacy rule as the name and address).

create or replace function public.mb_booking_customer_photos(p_ids bigint[])
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile();
begin
  return (select coalesce(jsonb_object_agg(b.id::text, p.photo_url), '{}')
          from mb_bookings b join mb_profiles p on p.id = b.customer_id
          where b.id = any(coalesce(p_ids, '{}')) and cardinality(coalesce(p_ids, '{}')) <= 500
            and b.status not in ('cancelled', 'declined')
            and p.photo_url <> ''
            and (b.therapist_id = v_uid or b.spa_id = v_uid or b.customer_id = v_uid or mb_is_admin()));
end $$;
revoke all on function public.mb_booking_customer_photos(bigint[]) from public, anon;
grant execute on function public.mb_booking_customer_photos(bigint[]) to authenticated;

-- Check (should show ok = 1)
select case when to_regprocedure('public.mb_booking_customer_photos(bigint[])') is not null then 1 else 0 end as ok;
