-- =====================================================================
-- Mira Wellness - timed booking pauses, no outside contact v1.28 (2026-12-05)
--
-- What it does:
--   * A customer with 3 accepted-but-unpaid bookings is paused for a SHORT time, growing each time:
--     1st = 30 minutes, 2nd = 1 hour, 3rd and after = 1 day (all editable in Admin > Settings).
--     The pause ends by itself; the unpaid count starts again from zero afterwards.
--     The customer gets a notification and a clear message ("paused until 3:45 PM").
--   * Repeated approved no-shows pause the customer for a few days (editable), then it ends by itself.
--   * Admin > Customers: "Paused until ..." tag and an Unpause button.
--   * Customers no longer get the therapist's phone number (they use the in-app chat).
--     The therapist still sees the customer's number; the customer is told the therapist may call
--     if they can't find the address.
--
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- Needs v1.27 first.
-- =====================================================================

alter table public.mb_profiles add column if not exists unpaid_pause_until timestamptz;
alter table public.mb_profiles add column if not exists unpaid_pause_count int not null default 0;
alter table public.mb_profiles add column if not exists unpaid_pause_last timestamptz;
alter table public.mb_profiles add column if not exists unpaid_counted_from timestamptz;
alter table public.mb_profiles add column if not exists noshow_cleared_at timestamptz;

insert into public.mb_settings (key, value) values
  ('unpaid_pause_1_min', '30'), ('unpaid_pause_2_min', '60'), ('unpaid_pause_3_min', '1440'),
  ('unpaid_pause_reset_days', '30'), ('noshow_pause_days', '7')
on conflict (key) do nothing;

-- readable times for messages (Manila time)
create or replace function public.mb_pause_when(p_ts timestamptz)
returns text language sql stable set search_path = public as $$
  select case when p_ts - now() > interval '12 hours' then to_char(p_ts at time zone 'Asia/Manila', 'Mon FMDD, FMHH12:MI AM')
              else to_char(p_ts at time zone 'Asia/Manila', 'FMHH12:MI AM') end;
$$;
create or replace function public.mb_mins_text(p_min int)
returns text language sql immutable set search_path = public as $$
  select case when p_min >= 1440 and p_min % 1440 = 0 then (p_min / 1440) || case when p_min / 1440 = 1 then ' day' else ' days' end
              when p_min >= 60 and p_min % 60 = 0 then (p_min / 60) || case when p_min / 60 = 1 then ' hour' else ' hours' end
              else p_min || ' minutes' end;
$$;

-- starts a pause when a customer's accepted bookings were left unpaid again
create or replace function public.mb_unpaid_pause_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare p mb_profiles; n int; v_lvl int; v_min int; v_until timestamptz; v_dur text; v_lim int := mb_setting_int('unpaid_limit', 3);
begin
  select * into p from mb_profiles where id = new.customer_id for update;
  if not found then return new; end if;
  select count(*) into n from mb_bookings b
   where b.customer_id = new.customer_id and b.cancel_reason = 'Payment not completed' and b.accepted_at is not null
     and b.updated_at > greatest(now() - interval '30 days', coalesce(p.unpaid_counted_from, '-infinity'::timestamptz));
  if n < v_lim then return new; end if;
  v_lvl := (case when p.unpaid_pause_last is not null and p.unpaid_pause_last > now() - make_interval(days => mb_setting_int('unpaid_pause_reset_days', 30))
                 then p.unpaid_pause_count else 0 end) + 1;
  v_min := case v_lvl when 1 then mb_setting_int('unpaid_pause_1_min', 30) when 2 then mb_setting_int('unpaid_pause_2_min', 60)
                      else mb_setting_int('unpaid_pause_3_min', 1440) end;
  v_until := now() + make_interval(mins => v_min);
  v_dur := mb_mins_text(v_min);
  update mb_profiles set unpaid_pause_until = v_until, unpaid_pause_count = v_lvl, unpaid_pause_last = now(), unpaid_counted_from = now()
   where id = new.customer_id;
  perform mb_notify(new.customer_id, '⏸ New bookings paused',
    case v_lvl when 1 then 'We noticed ' || v_lim || ' accepted bookings were not paid. To keep things fair for our therapists, new bookings are paused for ' || v_dur || '. You can book again after that.'
               when 2 then 'This is the second time your accepted bookings were left unpaid. New bookings are paused for ' || v_dur || '.'
               else 'Your accepted bookings were left unpaid again. New bookings are paused for ' || v_dur || '. Please only request a booking when you are ready to pay.' end,
    'index.html#bookings');
  return new;
end $$;
drop trigger if exists mb_unpaid_pause_check on public.mb_bookings;
create trigger mb_unpaid_pause_check after update on public.mb_bookings
  for each row when (new.cancel_reason = 'Payment not completed' and old.cancel_reason is distinct from new.cancel_reason and new.accepted_at is not null)
  execute function public.mb_unpaid_pause_check();

-- admin: end a pause early
create or replace function public.mb_admin_unpause(p_user uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  update mb_profiles set unpaid_pause_until = null, unpaid_pause_count = 0, unpaid_counted_from = now(), noshow_cleared_at = now() where id = p_user;
  perform mb_notify(p_user, 'You can book again ✅', 'Your bookings are unpaused. Thank you for your patience.', 'index.html');
  return jsonb_build_object('ok', true);
end $$;

-- Updated functions ----------------------------------------------------------------------------------
create or replace function public.mb_bookings_request()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if coalesce((select value from mb_settings where key = 'pay_after_accept'), '1') = '1' and new.status = 'awaiting_payment' and new.paid_at is null then
    new.status := 'pending';
  end if;
  if (select unpaid_pause_until from mb_profiles where id = new.customer_id) > now() then
    raise exception 'New bookings are paused until %. Please try again then.', mb_pause_when((select unpaid_pause_until from mb_profiles where id = new.customer_id));
  end if;
  if coalesce((select owed_amount from mb_profiles where id = new.customer_id), 0) > 0 then
    raise exception 'You have an unpaid no-show fee (₱%). Please contact support to settle it, then you can book again.', (select owed_amount from mb_profiles where id = new.customer_id)::int;
  end if;
  if (select count(*) from mb_disputes d where d.customer_id = new.customer_id and d.status = 'approved'
        and d.decided_at > greatest(now() - interval '60 days', coalesce((select noshow_cleared_at from mb_profiles where id = new.customer_id), '-infinity'::timestamptz))) >= mb_setting_int('customer_noshow_limit', 2)
     and (select max(d.decided_at) from mb_disputes d where d.customer_id = new.customer_id and d.status = 'approved') > now() - make_interval(days => mb_setting_int('noshow_pause_days', 7)) then
    raise exception 'New bookings are paused after repeated no-shows until %. Please try again then.',
      mb_pause_when((select max(d.decided_at) from mb_disputes d where d.customer_id = new.customer_id and d.status = 'approved') + make_interval(days => mb_setting_int('noshow_pause_days', 7)));
  end if;
  return new;
end $$;

create or replace function public.mb_arrived(p_booking bigint, p_lat numeric default null, p_lng numeric default null, p_acc numeric default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := mb_require_therapist(); b mb_bookings; v_dist int; v_ok boolean; v_radius int := mb_setting_int('arrival_radius_m', 150);
  v_has boolean := p_lat is not null and p_lng is not null;
begin
  select * into b from mb_bookings where id = p_booking and therapist_id = v_uid for update;
  if not found then raise exception 'Booking not found.'; end if;
  if b.status not in ('confirmed','on_the_way') then raise exception 'You can mark arrival only for a confirmed booking.'; end if;
  if now() < b.start_at - interval '90 minutes' then raise exception 'It is too early to mark arrival. Please wait until closer to the booking time.'; end if;
  if v_has and (p_lat not between -90 and 90 or p_lng not between -180 and 180) then raise exception 'Invalid location.'; end if;
  if v_has and b.cust_lat is not null then
    v_dist := mb_distance_m(b.cust_lat, b.cust_lng, p_lat, p_lng);
    v_ok := greatest(0, v_dist - least(coalesce(p_acc, 0), 100)) <= v_radius;
  end if;
  update mb_bookings set arrived_at = coalesce(arrived_at, now()),
         arrived_lat = case when v_has then round(p_lat, 6) else arrived_lat end,
         arrived_lng = case when v_has then round(p_lng, 6) else arrived_lng end,
         arrived_acc = case when v_has then round(coalesce(p_acc, 0))::int else arrived_acc end,
         arrived_dist_m = coalesce(v_dist, arrived_dist_m), arrived_ok = coalesce(v_ok, arrived_ok),
         status = case when status = 'confirmed' then 'on_the_way' else status end, updated_at = now()
   where id = b.id;
  if b.arrived_at is null then
    perform mb_notify(b.customer_id, '📍 Your therapist has arrived',
      coalesce((select display_name from mb_therapists where id = v_uid), 'Your therapist') || ' is at your address now. Please come out or reply in the app chat. Keep your phone on in case they call.', 'index.html#bookings');
  end if;
  return jsonb_build_object('ok', true, 'gps', v_has, 'verified', v_ok, 'distance_m', v_dist, 'radius_m', v_radius);
end $$;

create or replace function public.mb_set_booking_status(p_booking bigint, p_status text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := mb_require_therapist();
  b mb_bookings;
  v_ok boolean;
  v_title text; v_body text;
begin
  select * into b from mb_bookings where id = p_booking and therapist_id = v_uid for update;
  if not found then raise exception 'Booking not found.'; end if;
  if b.status = 'pending' and not mb_booking_active(b.status, b.created_at) then
    raise exception 'This request expired. The customer was told to choose another time.';
  end if;

  v_ok := (b.status = 'pending'     and p_status in ('confirmed','declined'))
       or (b.status = 'confirmed'   and p_status in ('on_the_way','in_progress'))
       or (b.status = 'on_the_way'  and p_status = 'in_progress')
       or (b.status = 'in_progress' and p_status = 'completed');
  if not v_ok then raise exception 'This step is not allowed right now.'; end if;
  if p_status = 'confirmed' and b.start_at < now() then raise exception 'This booking time has already passed.'; end if;
  if p_status = 'in_progress' and b.start_at > now() + interval '2 hours' then raise exception 'You can start the massage closer to the booking time.'; end if;

  update mb_bookings set status = p_status, updated_at = now(),
         payment_status = case when p_status = 'completed' and payment_method = 'cash' then 'paid' else payment_status end,
         cancelled_by = case when p_status = 'declined' then 'therapist' else cancelled_by end
  where id = b.id;

  if p_status = 'declined' then perform mb_queue_refund(b.id, 100, 'Therapist declined', false); end if;

  -- pay after accept: the booking now waits for the customer's payment
  if p_status = 'confirmed' and (select status from mb_bookings where id = b.id) = 'awaiting_payment' then
    perform mb_notify(b.customer_id, '✅ ' || coalesce((select display_name from mb_therapists where id = v_uid), 'Your therapist') || ' accepted!',
      'Pay ₱' || to_char(case when b.payment_method = 'gcash' then (select price from mb_bookings where id = b.id) else (select deposit_amount from mb_bookings where id = b.id) end, 'FM999,999') ||
      case when b.payment_method = 'gcash' then ' by GCash' else ' deposit by GCash' end || ' within ' || mb_setting_int('pay_minutes', 15) || ' minutes to confirm your ' || b.type_name || ' on ' || mb_when(b.start_at) || '.',
      'index.html#bookings');
    return jsonb_build_object('ok', true, 'status', 'awaiting_payment');
  end if;

  v_title := case p_status
    when 'confirmed'   then '✅ ' || coalesce((select display_name from mb_therapists where id = v_uid), 'Your therapist') || ' accepted!'
    when 'declined'    then 'Booking not accepted'
    when 'on_the_way'  then 'Your therapist is on the way'
    when 'in_progress' then 'Massage started'
    when 'completed'   then 'Massage completed - please rate' end;
  v_body := case p_status
    when 'confirmed'   then 'Your ' || b.type_name || ' is confirmed for ' || mb_when(b.start_at) || '. ' ||
                            case when b.payment_method = 'gcash' then 'Already paid by GCash ✅' else 'Please prepare ₱' || to_char(b.price - case when b.paid_at is not null then b.deposit_amount else 0 end,'FM999,999') || ' cash.' end
    when 'declined'    then 'The therapist is not available for ' || mb_when(b.start_at) || '. Open Bookings to send your request to other therapists.' ||
                            case when b.paid_at is not null then ' Your GCash payment will be fully refunded.' else '' end
    when 'on_the_way'  then 'Your therapist is heading to your address now. If they cannot find the location they may call you, so please keep your phone on.'
    when 'in_progress' then 'Enjoy your massage!'
    when 'completed'   then 'Thank you! Tap to rate your therapist.' end;
  perform mb_notify(b.customer_id, v_title, v_body, 'index.html#bookings');
  return jsonb_build_object('ok', true, 'status', p_status);
end $$;

create or replace function public.mb_booking_json(b public.mb_bookings, p_as text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', b.id, 'type_name', b.type_name, 'duration_min', b.duration_min,
    'start_at', b.start_at, 'end_at', b.end_at, 'address', b.address, 'area', b.area,
    'notes', b.notes, 'price', b.price, 'commission', b.commission, 'therapist_earning', b.therapist_earning,
    'payment_method', b.payment_method, 'payment_status', b.payment_status, 'paid_at', b.paid_at,
    'refund_amount', b.refund_amount, 'refund_status', b.refund_status,
    'cancel_fee', b.cancel_fee, 'therapist_fee_share', b.therapist_fee_share, 'deposit_amount', b.deposit_amount,
    'status', case when b.status in ('pending','awaiting_payment') and not mb_booking_active(b.status, b.created_at)
                   then case when b.status = 'awaiting_payment' then 'cancelled' else 'declined' end else b.status end,
    'pay_deadline', case when b.status = 'awaiting_payment' then b.created_at + make_interval(mins => mb_setting_int('pay_minutes', 15)) end,
    'cancel_reason', b.cancel_reason, 'cancelled_by', b.cancelled_by, 'created_at', b.created_at,
    'arrived_at', b.arrived_at, 'arrived_ok', b.arrived_ok, 'arrived_dist_m', b.arrived_dist_m, 'has_cust_location', b.cust_lat is not null,
    'noshow_status', b.noshow_status,
    'noshow_wait_until', case when b.arrived_at is not null then b.arrived_at + make_interval(mins => mb_setting_int('noshow_wait_min', 15)) end,
    'contact_attempts', case when b.arrived_at is not null then mb_contact_attempts(b) else 0 end,
    'dispute', (select jsonb_build_object('status', d.status, 'claimed_at', d.claimed_at, 'customer_note', d.customer_note, 'disputed', d.customer_disputed_at is not null,
                  'deadline', d.claimed_at + make_interval(hours => mb_setting_int('dispute_hours', 24)), 'decision', d.decision, 'admin_note', d.admin_note)
                from mb_disputes d where d.booking_id = b.id),
    'addons', b.addons, 'addons_total', b.addons_total,
    'accepted_at', b.accepted_at, 'refund_hold_until', b.refund_hold_until, 'service_id', b.service_id,
    'list_price', b.list_price, 'discount', b.discount, 'discount_label', b.discount_label,
    'accept_deadline', case when b.status = 'pending' then b.created_at + make_interval(mins => mb_setting_int('accept_min', 60)) end,
    'can_resend', p_as = 'customer' and b.start_at > now() + make_interval(mins => mb_setting_int('lead_min', 120) / 2)
       and ((b.status = 'declined' and b.updated_at > now() - make_interval(mins => mb_setting_int('resend_min', 15)))
         or (b.status = 'pending' and not mb_booking_active(b.status, b.created_at) and b.created_at > now() - make_interval(mins => mb_setting_int('accept_min', 60) + mb_setting_int('resend_min', 15)))
         or (b.status = 'cancelled' and b.refund_status = 'held'))
       and not exists (select 1 from mb_requests r where r.from_booking = b.id),
    'reviewed', exists (select 1 from mb_reviews r where r.booking_id = b.id),
    'therapist', (select jsonb_build_object('id', t.id, 'name', t.display_name, 'photo_url', t.photo_url,
                    'phone', case when p_as = 'admin' and b.status in ('confirmed','on_the_way','in_progress') then tp.phone else null end)
                  from mb_therapists t join mb_profiles tp on tp.id = t.id where t.id = b.therapist_id),
    'customer', (select jsonb_build_object('id', c.id, 'name', c.full_name,
                    'phone', case when p_as = 'admin' or b.status in ('pending','confirmed','on_the_way','in_progress') then b.contact_phone else null end)
                 from mb_profiles c where c.id = b.customer_id));
$$;

create or replace function public.mb_admin_save_setting2(p_key text, p_value text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v text := trim(coalesce(p_value,''));
begin
  perform mb_require_admin();
  if p_key = 'rush_hours' then
    if v <> '' and v !~ '^\s*\d{1,2}\s*-\s*\d{1,2}\s*(,\s*\d{1,2}\s*-\s*\d{1,2}\s*)*$' then raise exception 'Rush hours like: 7-10,16-20'; end if;
  elsif p_key in ('travel_same_min','travel_diff_min','travel_rush_min') then
    if v !~ '^\d+$' or v::int > 300 then raise exception 'Minutes: 0 to 300.'; end if;
  elsif p_key in ('strike_window_days','strike_s1_points','strike_s1_days','strike_s2_points','strike_s2_days','strike_hold_points') then
    if v !~ '^\d+$' or v::int < 1 or v::int > 365 then raise exception 'Please enter a number from 1 to 365.'; end if;
  elsif p_key = 'apology_amount' then
    if v !~ '^\d+$' or v::int > 1000 then raise exception 'Apology voucher: ₱0 to ₱1,000.'; end if;
  elsif p_key = 'refund_fee_pct' then
    if v !~ '^\d+(\.\d{1,2})?$' or v::numeric > 10 then raise exception 'Refund fee: 0 to 10%%.'; end if;
  elsif p_key in ('resend_min','open_request_min','refund_hold_min') then
    if v !~ '^\d+$' or v::int < 5 or v::int > 1440 then raise exception 'Minutes: 5 to 1440.'; end if;
  elsif p_key = 'unpaid_limit' then
    if v !~ '^\d+$' or v::int < 1 or v::int > 20 then raise exception 'Please enter 1 to 20.'; end if;
  elsif p_key in ('cancel_fee_accepted_pct','cancel_fee_onway_pct','noshow_fee_pct') then
    if v !~ '^\d+$' or v::int > 100 then raise exception 'Fee: 0 to 100%%.'; end if;
  elsif p_key = 'fee_therapist_share_pct' then
    if v !~ '^\d+$' or v::int > 100 then raise exception 'Therapist share: 0 to 100%%.'; end if;
  elsif p_key in ('accept_min','pay_minutes','cancel_hours','deposit_amount') then
    if v !~ '^\d+$' then raise exception 'Please enter a whole number.'; end if;
    if p_key = 'accept_min' and (v::int < 5 or v::int > 1440) then raise exception 'Minutes: 5 to 1440.'; end if;
    if p_key = 'pay_minutes' and (v::int < 5 or v::int > 1440) then raise exception 'Minutes: 5 to 1440.'; end if;
    if p_key = 'cancel_hours' and v::int > 72 then raise exception 'Hours: 0 to 72.'; end if;
    if p_key = 'deposit_amount' and v::int > 5000 then raise exception 'Deposit: 0 to 5000.'; end if;
  elsif p_key in ('unpaid_pause_1_min','unpaid_pause_2_min','unpaid_pause_3_min') then
    if v !~ '^\d+$' or v::int < 1 or v::int > 10080 then raise exception 'Minutes: 1 to 10080 (7 days).'; end if;
  elsif p_key in ('unpaid_pause_reset_days') then
    if v !~ '^\d+$' or v::int < 1 or v::int > 365 then raise exception 'Days: 1 to 365.'; end if;
  elsif p_key = 'noshow_pause_days' then
    if v !~ '^\d+$' or v::int < 1 or v::int > 90 then raise exception 'Days: 1 to 90.'; end if;
  elsif p_key in ('cancel_fee_early_pct','cancel_fee_late_pct') then
    if v !~ '^\d+$' or v::int > 100 then raise exception 'Fee: 0 to 100%%.'; end if;
  elsif p_key in ('cancel_early_hours','cancel_late_hours') then
    if v !~ '^\d+$' or v::int > 168 then raise exception 'Hours: 0 to 168.'; end if;
  elsif p_key in ('noshow_wait_min') then
    if v !~ '^\d+$' or v::int < 5 or v::int > 120 then raise exception 'Minutes: 5 to 120.'; end if;
  elsif p_key = 'dispute_hours' then
    if v !~ '^\d+$' or v::int < 1 or v::int > 168 then raise exception 'Hours: 1 to 168.'; end if;
  elsif p_key = 'arrival_radius_m' then
    if v !~ '^\d+$' or v::int < 30 or v::int > 2000 then raise exception 'Metres: 30 to 2000.'; end if;
  elsif p_key in ('customer_noshow_limit','false_claim_strike_after') then
    if v !~ '^\d+$' or v::int < 1 or v::int > 20 then raise exception 'Please enter 1 to 20.'; end if;
  elsif p_key = 'show_commission_note' then
    if v not in ('0','1') then raise exception 'Use 1 (show) or 0 (hide).'; end if;
  elsif p_key = 'pay_after_accept' then
    if v not in ('0','1') then raise exception 'Use 1 (on) or 0 (off).'; end if;
  else raise exception 'Unknown setting.'; end if;
  insert into mb_settings (key, value) values (p_key, v) on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.mb_admin_customers(p_search text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'id', p.id, 'full_name', p.full_name, 'phone', p.phone, 'email', p.email, 'area', p.area, 'address', p.address,
      'blocked', p.blocked,
      'paused_until', case when p.unpaid_pause_until > now() then p.unpaid_pause_until end, 'pause_count', p.unpaid_pause_count, 'owed', p.owed_amount,
      'noshows', (select count(*) from mb_disputes d where d.customer_id = p.id and d.status = 'approved' and d.decided_at > now() - interval '60 days'),
      'unpaid', (select count(*) from mb_bookings b where b.customer_id = p.id and b.cancel_reason = 'Payment not completed' and b.accepted_at is not null
                   and b.updated_at > greatest(now() - interval '30 days', coalesce(p.unpaid_counted_from, '-infinity'::timestamptz))), 'created_at', p.created_at, 'terms_accepted_at', p.terms_accepted_at,
      'verified', mb_is_verified(p.id),
      'is_therapist', exists (select 1 from mb_therapists t where t.id = p.id),
      'bookings', (select count(*) from mb_bookings b where b.customer_id = p.id),
      'cancelled', (select count(*) from mb_bookings b where b.customer_id = p.id and b.status = 'cancelled' and b.cancelled_by = 'customer'))
      order by p.created_at desc), '[]')
    from (select * from mb_profiles
          where coalesce(p_search,'') = '' or full_name ilike '%'||p_search||'%' or phone ilike '%'||p_search||'%' or email ilike '%'||p_search||'%'
          order by created_at desc limit 300) p);
end $$;

-- permissions ---------------------------------------------------------------------------------
revoke all on function public.mb_unpaid_pause_check() from public, anon, authenticated;
revoke all on function public.mb_admin_unpause(uuid) from public, anon;
grant execute on function public.mb_admin_unpause(uuid) to authenticated;
revoke all on function public.mb_bookings_request() from public, anon, authenticated;
revoke all on function public.mb_admin_customers(text) from public, anon;
grant execute on function public.mb_admin_customers(text) to authenticated;
revoke all on function public.mb_admin_save_setting2(text, text) from public, anon;
grant execute on function public.mb_admin_save_setting2(text, text) to authenticated;
revoke all on function public.mb_arrived(bigint, numeric, numeric, numeric) from public, anon;
grant execute on function public.mb_arrived(bigint, numeric, numeric, numeric) to authenticated;
revoke all on function public.mb_set_booking_status(bigint, text) from public, anon;
grant execute on function public.mb_set_booking_status(bigint, text) to authenticated;

select case when exists (select 1 from pg_proc where proname = 'mb_admin_unpause')
             and exists (select 1 from pg_trigger where tgname = 'mb_unpaid_pause_check')
             and exists (select 1 from information_schema.columns where table_name = 'mb_profiles' and column_name = 'unpaid_pause_until') then 1 else 0 end as ok;
