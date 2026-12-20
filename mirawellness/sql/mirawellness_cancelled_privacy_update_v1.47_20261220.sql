-- Mira Wellness v1.47: cancelled and not accepted bookings no longer send the customer's name, address, notes or pin to the therapist.
-- Safe to run more than once. Nothing is deleted: the customer and admin still see everything.

-- 1. Takes the customer's details out of one booking when it is cancelled or not accepted
create or replace function public.mb_hide_off_booking(j jsonb)
returns jsonb language sql immutable set search_path = public as $$
  select case when j->>'status' in ('cancelled','declined')
    then j || jsonb_build_object('address', '', 'area', '', 'notes', '', 'has_cust_location', false,
                                 'customer', jsonb_build_object('id', null, 'name', null, 'phone', null))
    else j end;
$$;

-- 2. The bookings list (same as v1.23, the therapist's list now goes through step 1)
create or replace function public.mb_my_bookings(p_as text default 'customer')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile();
begin
  if p_as = 'therapist' then
    if not exists (select 1 from mb_therapists where id = v_uid) then raise exception 'Therapists only.'; end if;
    return (select coalesce(jsonb_agg(mb_hide_off_booking(mb_booking_json(b, 'therapist')) order by b.start_at desc), '[]')
            from mb_bookings b where b.therapist_id = v_uid and (b.status <> 'awaiting_payment' or b.accepted_at is not null)
              and not (b.status = 'cancelled' and b.cancel_reason = 'Payment not completed')
              and b.start_at > now() - interval '120 days');
  end if;
  return (select coalesce(jsonb_agg(mb_booking_json(b, 'customer') order by b.start_at desc), '[]')
          from mb_bookings b where b.customer_id = v_uid and b.start_at > now() - interval '365 days');
end $$;

-- 3. The chat (same as v1.11, the therapist sees "Customer" instead of the name)
create or replace function public.mb_booking_messages(p_booking bigint, p_after bigint default 0)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); b mb_bookings; v_admin boolean := mb_is_admin();
begin
  select * into b from mb_bookings where id = p_booking;
  if not found or (b.customer_id <> v_uid and b.therapist_id <> v_uid and not v_admin) then
    raise exception 'Booking not found.';
  end if;
  -- mark the other person's messages as read (not when admin is only looking)
  if b.customer_id = v_uid or b.therapist_id = v_uid then
    update mb_messages set read_at = now()
    where booking_id = b.id and sender_id <> v_uid and read_at is null;
  end if;
  return jsonb_build_object(
    'can_send', (b.customer_id = v_uid or b.therapist_id = v_uid) and mb_chat_open(b),
    'status', b.status,
    'me', v_uid,
    'customer_id', b.customer_id, 'therapist_id', b.therapist_id,
    'customer_name', case when b.therapist_id = v_uid and b.status in ('cancelled','declined') then 'Customer'
                          else (select full_name from mb_profiles where id = b.customer_id) end,
    'therapist_name', (select display_name from mb_therapists where id = b.therapist_id),
    'messages', (select coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'sender_id', m.sender_id, 'body', m.body,
                   'created_at', m.created_at, 'read', m.read_at is not null) order by m.id), '[]')
                 from mb_messages m where m.booking_id = b.id and m.id > coalesce(p_after, 0)));
end $$;

-- 4. Who may call them
revoke all on function public.mb_hide_off_booking(jsonb) from public, anon, authenticated;
revoke all on function public.mb_my_bookings(text) from public, anon;
grant execute on function public.mb_my_bookings(text) to authenticated;
revoke all on function public.mb_booking_messages(bigint, bigint) from public, anon;
grant execute on function public.mb_booking_messages(bigint, bigint) to authenticated;

-- 5. Check (should show ok = 1)
select case when mb_hide_off_booking('{"status":"cancelled","address":"x","customer":{"name":"x"}}')->>'address' = ''
             and mb_hide_off_booking('{"status":"declined","address":"x","customer":{"name":"x"}}')->'customer'->>'name' is null
             and mb_hide_off_booking('{"status":"confirmed","address":"x","customer":{"name":"x"}}')->>'address' = 'x'
             and pg_get_functiondef('public.mb_my_bookings(text)'::regprocedure) like '%mb_hide_off_booking%'
             and pg_get_functiondef('public.mb_booking_messages(bigint,bigint)'::regprocedure) like '%''Customer''%' then 1 else 0 end as ok;
