-- Mira Wellness v1.63: the customer can cancel for free when the therapist is very late and has not arrived ("Therapist didn't arrive").
-- The minutes (60) can be changed in Admin > Settings. Needs v1.62. Safe to run more than once.
set lock_timeout = '15s';

-- 1. The setting: after how many minutes the customer may cancel for free
insert into public.mb_settings (key, value) values ('late_free_min', '60') on conflict (key) do nothing;

-- 2. The app, the refund policy and the FAQ read the number from here (same list as before, plus late_free_min)
create or replace function public.mb_public_settings()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'booking_days',    mb_setting_int('booking_days', 14),
    'lead_min',        mb_setting_int('lead_min', 120),
    'cancel_hours',    mb_setting_int('cancel_hours', 3),
    'accept_min',      mb_setting_int('accept_min', 15),
    'pay_minutes',     mb_setting_int('pay_minutes', 15),
    'deposit_amount',  case when coalesce((select value from mb_settings where key='online_payments'), '') in ('test','live')
                            then mb_setting_int('deposit_amount', 0) else 0 end,
    'online_payments', coalesce((select value from mb_settings where key='online_payments'), ''),
    'support_phone',   coalesce((select value from mb_settings where key='support_phone'), ''),
    'support_email',   coalesce((select value from mb_settings where key='support_email'), ''),
    'cancel_fee_accepted_pct', mb_setting_int('cancel_fee_accepted_pct', 20),
    'cancel_fee_onway_pct',    mb_setting_int('cancel_fee_onway_pct', 50),
    'noshow_fee_pct',          mb_setting_int('noshow_fee_pct', 50),
    'fee_therapist_share_pct', mb_setting_int('fee_therapist_share_pct', 80),
    'refund_hold_min',         mb_setting_int('refund_hold_min', 120),
    'open_request_min',        mb_setting_int('open_request_min', 30),
    'resend_min',              mb_setting_int('resend_min', 15),
    'commission_pct',          mb_setting_int('commission_pct', 20),
    'cancel_fee_early_pct',    mb_setting_int('cancel_fee_early_pct', 0),
    'cancel_fee_late_pct',     mb_setting_int('cancel_fee_late_pct', 50),
    'cancel_early_hours',      mb_setting_int('cancel_early_hours', 24),
    'cancel_late_hours',       mb_setting_int('cancel_late_hours', 3),
    'noshow_wait_min',         mb_setting_int('noshow_wait_min', 15),
    'dispute_hours',           mb_setting_int('dispute_hours', 24),
    'arrival_radius_m',        mb_setting_int('arrival_radius_m', 150),
    'late_free_min',           mb_setting_int('late_free_min', 60),
    'show_commission_note',    coalesce((select value from mb_settings where key = 'show_commission_note'), '1'));
$$;

-- 3. Admin changes the minutes
create or replace function public.mb_admin_save_late(p_key text, p_value text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v text := trim(coalesce(p_value, ''));
begin
  perform mb_require_admin();
  if p_key <> 'late_free_min' then raise exception 'Unknown setting.'; end if;
  if v !~ '^\d{1,4}$' or v::int not between 15 and 300 then raise exception 'Minutes: 15 to 300.'; end if;
  insert into mb_settings (key, value) values ('late_free_min', v) on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('ok', true);
end $$;

-- 4. The customer taps "Therapist didn't arrive": free cancel, full refund of anything paid online, and a report for Admin.
--    No automatic strike: the therapist can answer first, then Admin decides.
create or replace function public.mb_therapist_no_arrival(p_booking bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); b mb_bookings; v_from timestamptz; v_name text;
begin
  select * into b from mb_bookings where id = p_booking and customer_id = v_uid for update;
  if not found then raise exception 'Booking not found.'; end if;
  if b.status not in ('confirmed','on_the_way') then raise exception 'This booking can no longer be cancelled.'; end if;
  if b.arrived_at is not null then
    raise exception 'Your therapist marked that they arrived at %. If this is wrong, please tap "Report a problem".', to_char(b.arrived_at at time zone 'Asia/Manila', 'FMHH12:MI AM');
  end if;
  v_from := b.start_at + make_interval(mins => mb_setting_int('late_free_min', 60));
  if now() < v_from then
    raise exception 'Your therapist may be in traffic. If they are not there by %, you can cancel for free.', to_char(v_from at time zone 'Asia/Manila', 'FMHH12:MI AM');
  end if;
  update mb_bookings set status = 'cancelled', cancelled_by = 'system', cancel_reason = 'Therapist did not arrive', updated_at = now() where id = b.id;
  perform mb_queue_refund(b.id, 100, 'Therapist did not arrive', false);
  select display_name into v_name from mb_therapists where id = b.therapist_id;
  if not exists (select 1 from mb_reports where booking_id = b.id and reporter_id = v_uid and status = 'open') then
    insert into mb_reports (booking_id, reporter_id, role, reason, details)
    values (b.id, v_uid, 'customer', 'Therapist was late or did not come',
      'Sent by the app: the customer tapped "Therapist didn''t arrive" at ' || to_char(now() at time zone 'Asia/Manila', 'FMHH12:MI AM') || '. The massage was booked for ' || mb_when(b.start_at) || '. Cancelled for free.');
  end if;
  perform mb_notify(a.user_id, '⚠️ Therapist did not arrive', 'Booking #' || b.id || ' with ' || coalesce(v_name, 'a therapist') || ', ' || mb_when(b.start_at) || '. Cancelled for free. Please check both sides in Admin > Reports.', 'admin.html#reports')
    from mb_admins a;
  perform mb_notify(b.therapist_id, 'Booking cancelled: you did not arrive',
    'The customer said you did not arrive for the ' || b.type_name || ' on ' || mb_when(b.start_at) || ', so it was cancelled. If this is wrong, open the booking and tap "Report a problem".', 'therapist.html#bookings');
  return jsonb_build_object('ok', true);
end $$;

-- 5. Who can call what
revoke all on function public.mb_admin_save_late(text, text) from public, anon;
grant execute on function public.mb_admin_save_late(text, text) to authenticated;
revoke all on function public.mb_therapist_no_arrival(bigint) from public, anon;
grant execute on function public.mb_therapist_no_arrival(bigint) to authenticated;

-- Check (should show ok = 1)
select case when (public.mb_public_settings()->>'late_free_min')::int between 15 and 300
             and has_function_privilege('anon', 'public.mb_public_settings()', 'execute')
             and has_function_privilege('authenticated', 'public.mb_therapist_no_arrival(bigint)', 'execute')
             and not has_function_privilege('anon', 'public.mb_therapist_no_arrival(bigint)', 'execute')
             and not has_function_privilege('anon', 'public.mb_admin_save_late(text, text)', 'execute') then 1 else 0 end as ok;
