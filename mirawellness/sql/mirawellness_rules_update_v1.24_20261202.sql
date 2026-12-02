-- =====================================================================
-- Mira Wellness - business rules as admin settings v1.24 (2026-12-02)
--
-- What it does:
--   * The cancellation fees and the therapist's share are now Admin settings
--     (they were fixed numbers in the code):
--       - customer cancels AFTER the therapist accepted (not on the way): fee 20%
--       - customer cancels when the therapist is ON THE WAY: fee 50%
--       - customer NO-SHOW: fee 50%
--       - therapist's share of those fees: 80% (Mira Wellness keeps the rest)
--   * The app and the Refund Policy page read the numbers from the settings.
--   * Admin > Rules: a one-page sheet with the booking steps and every deadline / fee / commission,
--     always showing the live numbers.
--   Same behaviour as before until you change a number.
--
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- Needs v1.23 first.
-- =====================================================================

insert into public.mb_settings (key, value) values
  ('cancel_fee_accepted_pct', '20'), ('cancel_fee_onway_pct', '50'), ('noshow_fee_pct', '50'), ('fee_therapist_share_pct', '80')
on conflict (key) do nothing;

-- numbers the app needs to show (texts, refund preview)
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
    'commission_pct',          mb_setting_int('commission_pct', 20));
$$;

-- the cancel / refund / no-show functions now read the numbers from the settings
create or replace function public.mb_queue_refund(p_booking bigint, p_pct numeric, p_reason text, p_fee_to_therapist boolean)
returns numeric language plpgsql security definer set search_path = public as $$
declare b mb_bookings; v_amount numeric; v_fee numeric; v_base numeric;
begin
  select * into b from mb_bookings where id = p_booking for update;
  if not found or b.paid_at is null or b.paymongo_payment_id = '' or b.refund_status <> '' then
    return 0;
  end if;
  -- therapist cancelled a paid booking: keep the payment 2 hours so the customer can rebook instantly
  if b.status = 'cancelled' and b.cancelled_by = 'therapist' and p_pct >= 100 and b.start_at > now()
     and coalesce(current_setting('mb.force_refund', true), '') <> '1' then
    update mb_bookings set refund_status = 'held', refund_hold_until = now() + make_interval(mins => mb_setting_int('refund_hold_min', 120)) where id = b.id;
    perform mb_notify(b.customer_id, 'Your therapist cancelled 😞',
      'Sorry! Your payment is safe. Open Bookings to find another therapist now (no need to pay again), or get a full refund. ' ||
      'If you do nothing, the refund is sent automatically in ' || mb_setting_int('refund_hold_min', 120) || ' minutes.', 'index.html#bookings');
    return 0;
  end if;
  -- what was paid online: the full price (GCash) or the deposit (cash)
  v_base := case when b.payment_method = 'gcash' then b.price else b.deposit_amount end;
  if v_base <= 0 then return 0; end if;
  -- the fee is a % of the whole price, but we can only keep what was paid online
  v_fee := least(v_base, round(b.price * (100 - greatest(0, least(100, p_pct))) / 100.0, 2));
  v_amount := v_base - v_fee;
  update mb_bookings set
    refund_amount = v_amount,
    refund_status = case when v_amount > 0 then 'pending' else 'none' end,
    cancel_fee = v_fee,
    therapist_fee_share = case when p_fee_to_therapist then round(v_fee * mb_setting_int('fee_therapist_share_pct', 80) / 100.0, 2) else 0 end
  where id = b.id;
  if v_amount > 0 then
    insert into mb_refunds (booking_id, amount, payment_id, reason) values (b.id, v_amount, b.paymongo_payment_id, left(coalesce(p_reason,''), 200));
    perform mb_notify(b.customer_id, 'Refund on the way ↩️',
      'We are sending back ₱' || to_char(v_amount, 'FM999,999.00') || ' to your GCash for your ' || b.type_name ||
      case when b.payment_method = 'cash' then ' deposit.' else ' booking.' end ||
      case when v_fee > 0 then ' Cancellation fee: ₱' || to_char(v_fee, 'FM999,999.00') || '.' else '' end,
      'index.html#bookings');
  end if;
  return v_amount;
end $$;

create or replace function public.mb_cancel_booking(p_booking bigint, p_reason text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := mb_require_login();
  b mb_bookings;
  v_who text;
  v_hours int := mb_setting_int('cancel_hours', 3);
  v_pct numeric := 100;
begin
  select * into b from mb_bookings where id = p_booking for update;
  if not found then raise exception 'Booking not found.'; end if;
  if b.customer_id = v_uid then v_who := 'customer';
  elsif b.therapist_id = v_uid then v_who := 'therapist';
  elsif mb_is_admin() then v_who := 'admin';
  else raise exception 'Booking not found.'; end if;

  if b.status = 'awaiting_payment' then
    if v_who = 'therapist' then raise exception 'Booking not found.'; end if;
    update mb_bookings set status = 'cancelled', cancelled_by = v_who, cancel_reason = left(coalesce(nullif(p_reason,''), 'Payment not completed'), 300),
           updated_at = now() where id = b.id;
    return jsonb_build_object('ok', true);
  end if;

  if b.status not in ('pending','confirmed','on_the_way') then
    raise exception 'This booking can no longer be cancelled.';
  end if;
  -- cash bookings: late cancels must be done by phone (no way to charge a fee)
  if v_who = 'customer' and b.paid_at is null and b.status <> 'pending' and b.start_at < now() + make_interval(hours => v_hours) then
    raise exception 'It is less than % hours before your massage. Please call your therapist to cancel.', v_hours;
  end if;
  if v_who = 'therapist' and length(trim(coalesce(p_reason,''))) < 3 then
    raise exception 'Please write a short reason for the customer.';
  end if;

  update mb_bookings set status = 'cancelled', cancelled_by = v_who, cancel_reason = left(coalesce(p_reason,''), 300),
         updated_at = now() where id = b.id;

  -- GCash refund rules (from the Refund & Cancellation Policy)
  if v_who = 'customer' then
    v_pct := case b.status when 'pending' then 100 when 'confirmed' then 100 - mb_setting_int('cancel_fee_accepted_pct', 20) when 'on_the_way' then 100 - mb_setting_int('cancel_fee_onway_pct', 50) else 100 end;
  end if;
  perform mb_queue_refund(b.id, v_pct, 'Cancelled by ' || v_who, v_who = 'customer' and v_pct < 100);

  if v_who <> 'customer' then
    perform mb_notify(b.customer_id, 'Booking cancelled',
      'Your ' || b.type_name || ' on ' || mb_when(b.start_at) || ' was cancelled' ||
      case when coalesce(p_reason,'') <> '' then ': ' || p_reason else '.' end, 'index.html#bookings');
  end if;
  if v_who <> 'therapist' then
    perform mb_notify(b.therapist_id, 'Booking cancelled',
      'The ' || b.type_name || ' on ' || mb_when(b.start_at) || ' was cancelled by the ' || v_who || '.' ||
      case when v_who = 'customer' and v_pct < 100 and b.paid_at is not null
           then ' You get ₱' || to_char(round(least(case when b.payment_method = 'gcash' then b.price else b.deposit_amount end,
                                                   b.price * (100 - v_pct) / 100.0) * mb_setting_int('fee_therapist_share_pct', 80) / 100.0, 2), 'FM999,999.00') || ' from the cancellation fee.' else '' end,
      'therapist.html#bookings');
  end if;
  return jsonb_build_object('ok', true, 'refund_pct', case when b.paid_at is not null then v_pct else null end);
end $$;

create or replace function public.mb_report_no_show(p_booking bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); b mb_bookings;
begin
  select * into b from mb_bookings where id = p_booking and therapist_id = v_uid for update;
  if not found then raise exception 'Booking not found.'; end if;
  if b.status not in ('confirmed','on_the_way') then raise exception 'This step is not allowed right now.'; end if;
  if now() < b.start_at + interval '15 minutes' then
    raise exception 'Please wait until 15 minutes after the booking time (%).', to_char((b.start_at + interval '15 minutes') at time zone 'Asia/Manila', 'FMHH12:MI AM');
  end if;
  update mb_bookings set status = 'cancelled', cancelled_by = 'customer', cancel_reason = 'Customer no-show', updated_at = now() where id = b.id;
  perform mb_queue_refund(b.id, 100 - mb_setting_int('noshow_fee_pct', 50), 'Customer no-show', true);
  perform mb_notify(b.customer_id, 'Booking marked as no-show',
    'Your therapist could not reach you at the booking address for ' || mb_when(b.start_at) || '. The no-show fee was applied. Not true? Contact support.',
    'index.html#bookings');
  perform mb_notify(a.user_id, 'Customer no-show reported', 'Booking #' || b.id || ' (' || b.type_name || ', ' || mb_when(b.start_at) || ')', 'admin.html#bookings')
  from mb_admins a;
  return jsonb_build_object('ok', true);
end $$;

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
  elsif p_key = 'pay_after_accept' then
    if v not in ('0','1') then raise exception 'Use 1 (on) or 0 (off).'; end if;
  else raise exception 'Unknown setting.'; end if;
  insert into mb_settings (key, value) values (p_key, v) on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('ok', true);
end $$;

grant execute on function public.mb_public_settings() to anon, authenticated;
revoke all on function public.mb_queue_refund(bigint, numeric, text, boolean) from public, anon, authenticated;
revoke all on function public.mb_cancel_booking(bigint, text) from public, anon;
grant execute on function public.mb_cancel_booking(bigint, text) to authenticated;
revoke all on function public.mb_report_no_show(bigint) from public, anon;
grant execute on function public.mb_report_no_show(bigint) to authenticated;
revoke all on function public.mb_admin_save_setting2(text, text) from public, anon;
grant execute on function public.mb_admin_save_setting2(text, text) to authenticated;

select case when exists (select 1 from mb_settings where key = 'cancel_fee_accepted_pct')
             and (select pg_get_functiondef(p.oid) like '%cancel_fee_accepted_pct%' from pg_proc p where p.proname = 'mb_cancel_booking') then 1 else 0 end as ok;
