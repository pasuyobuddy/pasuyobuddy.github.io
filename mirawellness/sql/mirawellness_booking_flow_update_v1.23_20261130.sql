-- =====================================================================
-- Mira Wellness - new booking flow (Part B) v1.23 (2026-11-30)
--
-- What it does:
--   * PAY AFTER ACCEPT: a booking starts as a request (no payment). When the therapist
--     accepts, the customer pays within 15 minutes (GCash, or the deposit for cash) and
--     the booking is confirmed. Not paid in time = released. Customers who don't pay
--     3 times in 30 days can't make new requests.
--   * NOT ACCEPTED? The customer can send the request to other free therapists in the
--     same city, within a budget (each therapist's own price). First to accept gets it.
--   * ANY AVAILABLE THERAPIST: customers can ask all free therapists at once.
--   * THERAPIST CANCELS A PAID BOOKING: the payment is kept 2 hours so the customer can
--     find another therapist instantly (no paying again; cheaper = difference refunded),
--     or get a full refund right away. No action = automatic full refund.
--   * WAITLIST: a time that someone requested (not yet accepted) can be waitlisted; if it
--     frees up, the waitlisted customer is told first.
--   * Times are Admin settings (accept 15 min, pay 15 min, search 30 min, refund hold 120 min).
--
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- Needs v1.21 and v1.22 first. No Edge Function changes.
-- =====================================================================

-- 1. Columns, tables, settings ------------------------------------------------------
alter table public.mb_bookings add column if not exists accepted_at timestamptz;
alter table public.mb_bookings add column if not exists refund_hold_until timestamptz;
alter table public.mb_bookings add column if not exists carried_from bigint references public.mb_bookings(id) on delete set null;

create table if not exists public.mb_requests (
  id             bigserial primary key,
  customer_id    uuid not null references public.mb_profiles(id) on delete cascade,
  type_id        int not null references public.mb_massage_types(id),
  type_name      text not null,
  duration_min   int not null,
  start_at       timestamptz not null,
  area           text not null,
  address        text not null,
  contact_phone  text not null default '',
  notes          text not null default '',
  payment_method text not null default 'cash',
  budget         numeric(10,2),
  gender         text not null default '',
  code           text not null default '',
  exclude_therapist uuid,
  from_booking   bigint references public.mb_bookings(id) on delete set null,
  carry_amount   numeric(10,2) not null default 0,
  status         text not null default 'open' check (status in ('open','taken','expired','cancelled')),
  booking_id     bigint references public.mb_bookings(id) on delete set null,
  created_at     timestamptz not null default now(),
  expires_at     timestamptz not null
);
create index if not exists mb_requests_open on public.mb_requests (status, start_at);
create table if not exists public.mb_waitlist (
  id            bigserial primary key,
  customer_id   uuid not null references public.mb_profiles(id) on delete cascade,
  therapist_id  uuid not null references public.mb_therapists(id) on delete cascade,
  start_at      timestamptz not null,
  duration_min  int not null,
  created_at    timestamptz not null default now(),
  unique (customer_id, therapist_id, start_at)
);
alter table public.mb_requests enable row level security;
alter table public.mb_waitlist enable row level security;
revoke all on public.mb_requests, public.mb_waitlist from public, anon, authenticated;

insert into public.mb_settings (key, value) values
  ('pay_after_accept', '1'), ('resend_min', '15'), ('open_request_min', '30'), ('refund_hold_min', '120'), ('unpaid_limit', '3')
on conflict (key) do nothing;
-- answer time 15 minutes (was 60) unless the admin already changed it
update public.mb_settings set value = '15' where key = 'accept_min' and value = '60';

-- 2. New requests start without payment ------------------------------------------------
create or replace function public.mb_bookings_request()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if coalesce((select value from mb_settings where key = 'pay_after_accept'), '1') = '1' and new.status = 'awaiting_payment' and new.paid_at is null then
    new.status := 'pending';
  end if;
  if (select count(*) from mb_bookings b where b.customer_id = new.customer_id and b.cancel_reason = 'Payment not completed'
        and b.accepted_at is not null and b.updated_at > now() - interval '30 days') >= mb_setting_int('unpaid_limit', 3) then
    raise exception 'You did not pay for accepted bookings several times recently, so new requests are paused. Please contact support.';
  end if;
  return new;
end $$;
drop trigger if exists mb_bookings_request on public.mb_bookings;
create trigger mb_bookings_request before insert on public.mb_bookings
  for each row execute function public.mb_bookings_request();

-- the old app sent no "new request" message for bookings that needed payment first
create or replace function public.mb_bookings_request_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_name text;
begin
  if new.status = 'pending' and (new.payment_method = 'gcash' or new.deposit_amount > 0) and coalesce(current_setting('mb.taking', true), '') <> '1' then
    select full_name into v_name from mb_profiles where id = new.customer_id;
    perform mb_notify(new.therapist_id, 'New booking request',
      coalesce(nullif(v_name,''),'A customer') || ' requests ' || new.type_name || ' ' || new.duration_min || ' min on ' || mb_when(new.start_at) ||
      ' (' || case when new.payment_method = 'gcash' then 'GCash' else 'cash' end || ', pays after you accept). Please answer within ' || mb_setting_int('accept_min', 15) || ' minutes.',
      'therapist.html#bookings');
  end if;
  return null;
end $$;
drop trigger if exists mb_bookings_request_notify on public.mb_bookings;
create trigger mb_bookings_request_notify after insert on public.mb_bookings
  for each row execute function public.mb_bookings_request_notify();

-- accepting: needs payment -> wait for payment (the pay time starts now). Runs after the wallet check.
create or replace function public.mb_bookings_zz_accept()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.status = 'pending' and new.status = 'confirmed' then
    new.accepted_at := now();
    if new.paid_at is null and (new.payment_method = 'gcash' or new.deposit_amount > 0) then
      new.status := 'awaiting_payment';
      new.created_at := now();   -- the payment time window starts at acceptance
    end if;
  end if;
  return new;
end $$;
drop trigger if exists mb_bookings_zz_accept on public.mb_bookings;
create trigger mb_bookings_zz_accept before update of status on public.mb_bookings
  for each row execute function public.mb_bookings_zz_accept();

-- 3. Waitlist ---------------------------------------------------------------------------
-- a slot is "held" when only an unaccepted request blocks it
create or replace function public.mb_held_slots(p_therapist uuid, p_date date, p_duration int, p_area text default null)
returns jsonb language sql stable security definer set search_path = public as $$
  with free as (select jsonb_array_elements_text(mb_get_slots(p_therapist, p_date, p_duration, p_area)) as s)
  select coalesce(jsonb_agg(distinct to_char(b.start_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')), '[]')
  from mb_bookings b
  where b.therapist_id = p_therapist and b.status = 'pending' and mb_booking_active(b.status, b.created_at)
    and (b.start_at at time zone 'Asia/Manila')::date = p_date and b.duration_min = p_duration
    and b.customer_id is distinct from auth.uid()
    and not exists (select 1 from free where free.s = to_char(b.start_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'));
$$;

create or replace function public.mb_join_waitlist(p_therapist uuid, p_start timestamptz, p_duration int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile();
begin
  if p_start < now() then raise exception 'This time has passed.'; end if;
  insert into mb_waitlist (customer_id, therapist_id, start_at, duration_min) values (v_uid, p_therapist, p_start, p_duration)
  on conflict do nothing;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.mb_bookings_waitlist()
returns trigger language plpgsql security definer set search_path = public as $$
declare w record;
begin
  if old.status in ('pending','awaiting_payment') and new.status in ('declined','cancelled') and new.start_at > now() then
    for w in select * from mb_waitlist where therapist_id = new.therapist_id
               and start_at < new.end_at and start_at + make_interval(mins => duration_min) > new.start_at loop
      perform mb_notify(w.customer_id, '🎉 A time is free now!',
        coalesce((select display_name from mb_therapists where id = new.therapist_id), 'Your therapist') || ' is free on ' || mb_when(w.start_at) ||
        '. Book it fast before someone else does.', 'index.html#t/' || new.therapist_id);
      delete from mb_waitlist where id = w.id;
    end loop;
  end if;
  return null;
end $$;
drop trigger if exists mb_bookings_waitlist on public.mb_bookings;
create trigger mb_bookings_waitlist after update of status on public.mb_bookings
  for each row execute function public.mb_bookings_waitlist();

-- 4. Booking steps, payment, refunds, jobs and booking details (same as v1.13 + the new flow)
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
    when 'on_the_way'  then 'Your therapist is heading to your address now.'
    when 'in_progress' then 'Enjoy your massage!'
    when 'completed'   then 'Thank you! Tap to rate your therapist.' end;
  perform mb_notify(b.customer_id, v_title, v_body, 'index.html#bookings');
  return jsonb_build_object('ok', true, 'status', p_status);
end $$;

create or replace function public.mb_mark_paid(p_booking bigint, p_session text, p_payment_id text, p_amount_centavos bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare b mb_bookings; v_name text;
begin
  select * into b from mb_bookings where id = p_booking for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'booking not found'); end if;
  if b.paid_at is not null then return jsonb_build_object('ok', true, 'already', true); end if;
  if b.payment_method <> 'gcash' and b.deposit_amount <= 0 then return jsonb_build_object('ok', false, 'reason', 'nothing to pay online'); end if;
  if p_amount_centavos <> round((case when b.payment_method = 'gcash' then b.price else b.deposit_amount end) * 100) then
    return jsonb_build_object('ok', false, 'reason', 'amount mismatch',
      'expected', round((case when b.payment_method = 'gcash' then b.price else b.deposit_amount end) * 100), 'got', p_amount_centavos);
  end if;

  update mb_bookings set payment_status = case when payment_method = 'gcash' then 'paid' else 'deposit_paid' end, paid_at = now(),
         paymongo_payment_id = coalesce(nullif(p_payment_id, ''), paymongo_payment_id),
         paymongo_session_id = coalesce(nullif(p_session, ''), paymongo_session_id),
         updated_at = now()
  where id = b.id;

  if b.status = 'awaiting_payment' and b.accepted_at is not null and mb_booking_active(b.status, b.created_at) then
    -- pay after accept: confirmed now
    update mb_bookings set status = 'confirmed', updated_at = now() where id = b.id;
    perform mb_notify(b.therapist_id, 'Customer paid ✅ booking confirmed',
      b.type_name || ' ' || b.duration_min || ' min on ' || mb_when(b.start_at) || ' at ' || b.area || '. ' ||
      case when b.payment_method = 'gcash' then 'Paid by GCash, no cash to collect.' else 'Deposit paid, collect ₱' || to_char(b.price - b.deposit_amount, 'FM999,999') || ' cash.' end,
      'therapist.html#bookings');
    perform mb_notify(b.customer_id, 'Booking confirmed ✅',
      'Thank you! Your ' || b.type_name || ' on ' || mb_when(b.start_at) || ' is confirmed.' ||
      case when b.payment_method = 'cash' then ' Pay ₱' || to_char(b.price - b.deposit_amount, 'FM999,999') || ' cash after the massage.' else '' end, 'index.html#bookings');
  elsif b.status = 'awaiting_payment' and b.accepted_at is null then
    -- the therapist's answer time starts now
    update mb_bookings set status = 'pending', created_at = now() where id = b.id;
    select full_name into v_name from mb_profiles where id = b.customer_id;
    if b.payment_method = 'gcash' then
      perform mb_notify(b.therapist_id, 'New booking request 💙 paid',
        coalesce(nullif(v_name,''),'A customer') || ' booked and paid ' || b.type_name || ' ' || b.duration_min || ' min on ' || mb_when(b.start_at) || '. Please accept.',
        'therapist.html#bookings');
      perform mb_notify(b.customer_id, 'Payment received ✅',
        'Thank you! ₱' || to_char(b.price, 'FM999,999') || ' paid by GCash. Waiting for your therapist to accept.', 'index.html#bookings');
    else
      perform mb_notify(b.therapist_id, 'New booking request (deposit paid)',
        coalesce(nullif(v_name,''),'A customer') || ' booked ' || b.type_name || ' ' || b.duration_min || ' min on ' || mb_when(b.start_at) ||
        '. Deposit ₱' || to_char(b.deposit_amount, 'FM999,999') || ' paid, collect ₱' || to_char(b.price - b.deposit_amount, 'FM999,999') || ' cash. Please accept.',
        'therapist.html#bookings');
      perform mb_notify(b.customer_id, 'Deposit received ✅',
        'Thank you! ₱' || to_char(b.deposit_amount, 'FM999,999') || ' deposit paid. Pay ₱' || to_char(b.price - b.deposit_amount, 'FM999,999') ||
        ' cash after the massage. Waiting for your therapist to accept.', 'index.html#bookings');
    end if;
  else
    -- paid after the booking already expired or was cancelled: give everything back
    perform mb_queue_refund(b.id, 100, 'Paid after the booking expired', false);
  end if;
  return jsonb_build_object('ok', true);
end $$;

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
    therapist_fee_share = case when p_fee_to_therapist then round(v_fee * 0.8, 2) else 0 end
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

create or replace function public.mb_run_jobs()
returns int language plpgsql security definer set search_path = public as $$
declare b record; n int := 0;
begin
  for b in select * from mb_bookings where status = 'awaiting_payment' and not mb_booking_active(status, created_at) for update skip locked loop
    update mb_bookings set status = 'cancelled', cancelled_by = 'system', cancel_reason = 'Payment not completed', updated_at = now() where id = b.id;
    if b.accepted_at is not null then
      perform mb_notify(b.therapist_id, 'Booking released', 'The customer did not pay in time for ' || mb_when(b.start_at) || '. You are free at that time again.', 'therapist.html#bookings');
      perform mb_notify(b.customer_id, 'Booking released', 'You did not pay in time, so your ' || b.type_name || ' on ' || mb_when(b.start_at) || ' was released.', 'index.html#bookings');
    end if;
    n := n + 1;
  end loop;
  for b in select * from mb_bookings where status = 'pending' and not mb_booking_active(status, created_at) for update skip locked loop
    update mb_bookings set status = 'declined', cancelled_by = 'system', cancel_reason = 'Not accepted in time', updated_at = now() where id = b.id;
    perform mb_queue_refund(b.id, 100, 'Not accepted in time', false);
    perform mb_notify(b.customer_id, 'Booking not accepted', 'The therapist did not answer in time for ' || mb_when(b.start_at) || '. Open Bookings to send your request to other therapists.' ||
      case when b.paid_at is not null then ' Your GCash payment will be fully refunded.' else '' end, 'index.html');
    n := n + 1;
  end loop;
  for b in select * from mb_bookings where status = 'confirmed' and not reminded_24h
             and start_at between now() + interval '1 hour' and now() + interval '24 hours' for update skip locked loop
    update mb_bookings set reminded_24h = true where id = b.id;
    if b.start_at > now() + interval '20 hours' then
      perform mb_notify(b.customer_id, 'Reminder: massage tomorrow', b.type_name || ' at ' || mb_when(b.start_at) || '.', 'index.html#bookings');
      perform mb_notify(b.therapist_id, 'Reminder: booking tomorrow', b.type_name || ' at ' || mb_when(b.start_at) || ', ' || b.area || '.', 'therapist.html#bookings');
    end if;
    n := n + 1;
  end loop;
  for b in select * from mb_bookings where status = 'confirmed' and not reminded_1h
             and start_at between now() and now() + interval '70 minutes' for update skip locked loop
    update mb_bookings set reminded_1h = true, reminded_24h = true where id = b.id;
    perform mb_notify(b.customer_id, 'Your massage is in 1 hour', b.type_name || ' at ' || mb_when(b.start_at) || '. ' ||
      case when b.payment_method = 'gcash' then 'Already paid by GCash ✅' else 'Please prepare ₱' || to_char(b.price - case when b.paid_at is not null then b.deposit_amount else 0 end,'FM999,999') || ' cash.' end, 'index.html#bookings');
    perform mb_notify(b.therapist_id, 'Booking in 1 hour', b.type_name || ' at ' || b.address, 'therapist.html#bookings');
    n := n + 1;
  end loop;
  n := n + mb_run_jobs_b();
  return n;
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
                    'phone', case when p_as in ('customer','admin') and b.status in ('confirmed','on_the_way','in_progress') then tp.phone else null end)
                  from mb_therapists t join mb_profiles tp on tp.id = t.id where t.id = b.therapist_id),
    'customer', (select jsonb_build_object('id', c.id, 'name', c.full_name,
                    'phone', case when p_as = 'admin' or b.status in ('pending','confirmed','on_the_way','in_progress') then b.contact_phone else null end)
                 from mb_profiles c where c.id = b.customer_id));
$$;

create or replace function public.mb_my_bookings(p_as text default 'customer')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile();
begin
  if p_as = 'therapist' then
    if not exists (select 1 from mb_therapists where id = v_uid) then raise exception 'Therapists only.'; end if;
    return (select coalesce(jsonb_agg(mb_booking_json(b, 'therapist') order by b.start_at desc), '[]')
            from mb_bookings b where b.therapist_id = v_uid and (b.status <> 'awaiting_payment' or b.accepted_at is not null)
              and not (b.status = 'cancelled' and b.cancel_reason = 'Payment not completed')
              and b.start_at > now() - interval '120 days');
  end if;
  return (select coalesce(jsonb_agg(mb_booking_json(b, 'customer') order by b.start_at desc), '[]')
          from mb_bookings b where b.customer_id = v_uid and b.start_at > now() - interval '365 days');
end $$;

-- 5. Open requests: "send to other therapists" and "any available therapist" -------------
-- the service this therapist would do for the request (null = not eligible)
create or replace function public.mb_req_service(r public.mb_requests, p_therapist uuid)
returns bigint language sql stable security definer set search_path = public as $$
  select s.id from mb_services s join mb_therapists th on th.id = s.therapist_id
  where s.therapist_id = p_therapist and s.active and s.type_id = r.type_id and s.duration_min = r.duration_min
    and th.status = 'approved' and th.id <> r.customer_id and th.id is distinct from r.exclude_therapist
    and (r.gender = '' or th.gender = r.gender)
    and (th.area = r.area or r.area = any(th.service_areas))
    and (r.budget is null or s.price <= r.budget)
    and mb_get_slots(th.id, (r.start_at at time zone 'Asia/Manila')::date, r.duration_min, r.area)
        @> to_jsonb(array[to_char(r.start_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')])
  order by s.price limit 1;
$$;

-- tell every eligible therapist; returns how many
create or replace function public.mb_req_broadcast(r public.mb_requests)
returns int language plpgsql security definer set search_path = public as $$
declare t record; n int := 0; v_sid bigint; v_price numeric; v_earn numeric;
begin
  for t in select id from mb_therapists where status = 'approved' loop
    v_sid := mb_req_service(r, t.id);
    if v_sid is not null then
      select price into v_price from mb_services where id = v_sid;
      v_earn := v_price - round(v_price * mb_setting_int('commission_pct', 20) / 100.0);
      perform mb_notify(t.id, '🔔 Open booking near you',
        r.type_name || ' ' || r.duration_min || ' min · ' || r.area || ' · ' || mb_when(r.start_at) || ' · your price ₱' || to_char(v_price, 'FM999,999') ||
        ' (you earn about ₱' || to_char(v_earn, 'FM999,999') || '). First to accept gets it!', 'therapist.html#bookings');
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

create or replace function public.mb_req_json(r public.mb_requests)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', r.id, 'type_name', r.type_name, 'duration_min', r.duration_min, 'start_at', r.start_at, 'area', r.area,
    'budget', r.budget, 'gender', r.gender, 'payment_method', r.payment_method, 'status', case when r.status = 'open' and r.expires_at < now() then 'expired' else r.status end,
    'expires_at', r.expires_at, 'created_at', r.created_at, 'carry_amount', r.carry_amount, 'booking_id', r.booking_id, 'from_booking', r.from_booking);
$$;

-- free times when at least one matching therapist is free (for "any available therapist")
create or replace function public.mb_any_slots(p_type int, p_duration int, p_date date, p_area text, p_gender text default '', p_budget numeric default null)
returns jsonb language sql stable security definer set search_path = public as $$
  with th as (
    select t.id, s.price from mb_therapists t join mb_services s on s.therapist_id = t.id and s.active and s.type_id = p_type and s.duration_min = p_duration
    where t.status = 'approved' and t.id is distinct from auth.uid() and (t.area = p_area or p_area = any(t.service_areas))
      and (coalesce(p_gender,'') = '' or t.gender = p_gender) and (p_budget is null or s.price <= p_budget)
  ), sl as (select jsonb_array_elements_text(mb_get_slots(th.id, p_date, p_duration, p_area)) as s, th.id from th)
  select jsonb_build_object(
    'slots', coalesce((select jsonb_agg(x.s order by x.s) from (select s, count(distinct id) n from sl group by s) x), '[]'),
    'counts', coalesce((select jsonb_object_agg(x.s, x.n) from (select s, count(distinct id) n from sl group by s) x), '{}'),
    'therapists', (select count(*) from th), 'min_price', (select min(price) from th), 'max_price', (select max(price) from th));
$$;

-- price range in a city for a massage (for the budget choice)
create or replace function public.mb_price_range(p_type int, p_duration int, p_area text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('min', min(s.price), 'max', max(s.price), 'n', count(distinct t.id))
  from mb_therapists t join mb_services s on s.therapist_id = t.id and s.active and s.type_id = p_type and s.duration_min = p_duration
  where t.status = 'approved' and mb_th_open(t.id) and (t.area = p_area or p_area = any(t.service_areas));
$$;

-- customer: ask all free therapists at once
create or replace function public.mb_request_any(p_type int, p_duration int, p_start timestamptz, p_area text, p_address text, p_phone text,
  p_notes text default '', p_payment text default 'cash', p_budget numeric default null, p_gender text default '', p_code text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile(); r mb_requests; n int; v_type text;
begin
  if (select blocked from mb_profiles where id = v_uid) then raise exception 'Your account cannot make bookings. Please contact support.'; end if;
  if not exists (select 1 from mb_profiles where id = v_uid and terms_accepted_at is not null) then
    raise exception 'Please accept the Terms & Conditions, Privacy Policy and Refund Policy before booking.';
  end if;
  if length(trim(coalesce(p_address,''))) < 8 then raise exception 'Please enter your full address.'; end if;
  if length(regexp_replace(coalesce(p_phone,''), '\D', '', 'g')) < 10 then raise exception 'Please enter a valid mobile number.'; end if;
  if coalesce(p_payment,'cash') not in ('cash','gcash') then raise exception 'Unknown payment method.'; end if;
  if p_payment = 'gcash' and coalesce((select value from mb_settings where key = 'online_payments'), '') not in ('test','live') then
    raise exception 'GCash payment is not available yet. Please choose cash.';
  end if;
  if (select count(*) from mb_requests where customer_id = v_uid and status = 'open' and expires_at > now()) >= 3 then
    raise exception 'You already have open requests. Please wait for an answer.';
  end if;
  select name into v_type from mb_massage_types where id = p_type and active;
  if v_type is null then raise exception 'This massage is not available.'; end if;
  if p_phone is not null and mb_is_verified(v_uid) then select phone into p_phone from mb_profiles where id = v_uid; end if;
  insert into mb_requests (customer_id, type_id, type_name, duration_min, start_at, area, address, contact_phone, notes, payment_method, budget, gender, code, expires_at)
  values (v_uid, p_type, v_type, p_duration, p_start, left(p_area,60), left(trim(p_address),300), left(trim(p_phone),20), left(coalesce(p_notes,''),500),
          coalesce(p_payment,'cash'), p_budget, coalesce(p_gender,''), upper(left(trim(coalesce(p_code,'')),40)),
          least(now() + make_interval(mins => mb_setting_int('open_request_min', 30)), p_start - make_interval(mins => 30)))
  returning * into r;
  n := mb_req_broadcast(r);
  if n = 0 then raise exception 'Sorry, no therapist is free at that time. Please choose another time.'; end if;
  return mb_req_json(r) || jsonb_build_object('therapists', n);
end $$;

-- customer: send a declined / unanswered / therapist-cancelled booking to other therapists
create or replace function public.mb_resend_booking(p_booking bigint, p_budget numeric default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile(); b mb_bookings; r mb_requests; n int; v_type int; v_carry numeric := 0; j jsonb;
begin
  select * into b from mb_bookings where id = p_booking and customer_id = v_uid for update;
  if not found then raise exception 'Booking not found.'; end if;
  j := mb_booking_json(b, 'customer');
  if not coalesce((j->>'can_resend')::boolean, false) then raise exception 'This booking can no longer be sent to other therapists. Please make a new booking.'; end if;
  select type_id into v_type from mb_services where id = b.service_id;
  if b.status = 'cancelled' and b.refund_status = 'held' then
    v_carry := case when b.payment_method = 'gcash' then b.price else b.deposit_amount end;
    p_budget := least(coalesce(p_budget, b.price), coalesce(b.list_price, b.price));   -- the payment must cover the new price
  end if;
  if b.status = 'pending' then update mb_bookings set status = 'declined', cancelled_by = 'system', cancel_reason = 'Not accepted in time', updated_at = now() where id = b.id; end if;
  insert into mb_requests (customer_id, type_id, type_name, duration_min, start_at, area, address, contact_phone, notes, payment_method, budget,
                           exclude_therapist, from_booking, carry_amount, expires_at)
  values (v_uid, v_type, b.type_name, b.duration_min, b.start_at, b.area, b.address, b.contact_phone, b.notes, b.payment_method, p_budget,
          b.therapist_id, b.id, v_carry, least(now() + make_interval(mins => mb_setting_int('open_request_min', 30)), b.start_at - make_interval(mins => 30)))
  returning * into r;
  n := mb_req_broadcast(r);
  if n = 0 then raise exception 'Sorry, no other therapist is free at that time%. Please choose another time.',
    case when p_budget is not null then ' within ₱' || to_char(p_budget, 'FM999,999') else '' end; end if;
  if v_carry > 0 then update mb_bookings set refund_status = 'carrying' where id = b.id; end if;
  return mb_req_json(r) || jsonb_build_object('therapists', n);
end $$;

-- give back a payment that was kept for rebooking
create or replace function public.mb_release_held(p_booking bigint)
returns numeric language plpgsql security definer set search_path = public as $$
declare v numeric;
begin
  update mb_bookings set refund_status = '' where id = p_booking and refund_status in ('held','carrying');
  if not found then return 0; end if;
  perform set_config('mb.force_refund', '1', true);
  v := mb_queue_refund(p_booking, 100, 'Therapist cancelled', false);
  perform set_config('mb.force_refund', '', true);
  return v;
end $$;

create or replace function public.mb_refund_now(p_booking bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile();
begin
  if not exists (select 1 from mb_bookings where id = p_booking and customer_id = v_uid and refund_status = 'held') then
    raise exception 'Nothing to refund here.';
  end if;
  return jsonb_build_object('refund', mb_release_held(p_booking));
end $$;

create or replace function public.mb_cancel_request(p_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile(); r mb_requests;
begin
  select * into r from mb_requests where id = p_id and customer_id = v_uid for update;
  if not found or r.status <> 'open' then raise exception 'This request is already closed.'; end if;
  update mb_requests set status = 'cancelled' where id = r.id;
  if r.carry_amount > 0 then perform mb_release_held(r.from_booking); end if;
  return mb_req_json((select x from mb_requests x where x.id = r.id));
end $$;

create or replace function public.mb_my_requests()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile();
begin
  return (select coalesce(jsonb_agg(mb_req_json(r) order by r.id desc), '[]') from mb_requests r
          where r.customer_id = v_uid and (r.status = 'open' or r.created_at > now() - interval '1 day'));
end $$;

-- therapist: open requests I can take
create or replace function public.mb_open_requests()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist();
begin
  return (select coalesce(jsonb_agg(mb_req_json(r) || jsonb_build_object('price', s.price,
             'earning', s.price - round(s.price * mb_setting_int('commission_pct', 20) / 100.0), 'notes', left(r.notes, 140)) order by r.start_at), '[]')
          from mb_requests r join lateral (select mb_req_service(r, v_uid) as sid) q on q.sid is not null
          join mb_services s on s.id = q.sid
          where r.status = 'open' and r.expires_at > now());
end $$;

-- therapist: take an open request -> a booking with this therapist (first one wins)
create or replace function public.mb_take_request(p_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); r mb_requests; s mb_services; v_id bigint; b mb_bookings; v_need numeric; v_pct int := mb_setting_int('commission_pct', 20);
        v_dep numeric := 0; v_online boolean := coalesce((select value from mb_settings where key = 'online_payments'), '') in ('test','live');
begin
  select * into r from mb_requests where id = p_id for update;
  if not found or r.status <> 'open' or r.expires_at < now() then raise exception 'Sorry, another therapist already took this booking.'; end if;
  select * into s from mb_services where id = mb_req_service(r, v_uid);
  if not found then raise exception 'You are not free at that time (or the price/city does not match).'; end if;
  if r.payment_method = 'cash' and v_online then v_dep := least(s.price, greatest(0, mb_setting_int('deposit_amount', 0))); end if;
  perform set_config('mb.taking', '1', true);
  perform set_config('mb.promo_code', r.code, true);
  insert into mb_bookings (customer_id, therapist_id, service_id, type_name, duration_min, start_at, end_at, address, area, contact_phone, notes,
                           price, commission, therapist_earning, payment_method, status, deposit_amount)
  values (r.customer_id, v_uid, s.id, r.type_name, s.duration_min, r.start_at, r.start_at + make_interval(mins => s.duration_min), r.address, r.area,
          r.contact_phone, r.notes, s.price, round(s.price * v_pct / 100.0), s.price - round(s.price * v_pct / 100.0), r.payment_method, 'pending', v_dep)
  returning id into v_id;
  perform set_config('mb.promo_code', '', true);
  -- payment carried over from a cancelled booking
  if r.carry_amount > 0 then
    select * into b from mb_bookings where id = v_id;
    v_need := case when b.payment_method = 'gcash' then b.price else b.deposit_amount end;
    if r.carry_amount >= v_need then
      update mb_bookings set paid_at = now(), payment_status = case when payment_method = 'gcash' then 'paid' else 'deposit_paid' end,
             paymongo_payment_id = (select paymongo_payment_id from mb_bookings where id = r.from_booking), carried_from = r.from_booking
      where id = v_id;
      update mb_bookings set refund_status = 'carried' where id = r.from_booking;
      if r.carry_amount > v_need then   -- cheaper: give back the difference
        insert into mb_refunds (booking_id, amount, payment_id, reason)
        values (r.from_booking, r.carry_amount - v_need, (select paymongo_payment_id from mb_bookings where id = r.from_booking), 'Rebooked cheaper');
        update mb_bookings set refund_amount = r.carry_amount - v_need where id = r.from_booking;
        perform mb_notify(r.customer_id, 'Refund on the way ↩️', 'Your new booking is cheaper, so ₱' || to_char(r.carry_amount - v_need, 'FM999,990.00') || ' goes back to your GCash.', 'index.html#bookings');
      end if;
    else
      perform mb_release_held(r.from_booking);   -- should not happen (budget), but never keep money
    end if;
  end if;
  update mb_requests set status = 'taken', booking_id = v_id where id = r.id;
  perform mb_set_booking_status(v_id, 'confirmed');
  perform set_config('mb.taking', '', true);
  select * into b from mb_bookings where id = v_id;
  if b.status = 'confirmed' and r.carry_amount > 0 then
    perform mb_notify(r.customer_id, '✅ New therapist found!', coalesce((select display_name from mb_therapists where id = v_uid), 'A therapist') ||
      ' will do your ' || b.type_name || ' on ' || mb_when(b.start_at) || '. Already paid ✅', 'index.html#bookings');
  end if;
  return jsonb_build_object('ok', true, 'booking_id', v_id, 'status', b.status);
end $$;

-- 6. Jobs: expire open requests, send held refunds ---------------------------------------------
create or replace function public.mb_run_jobs_b()
returns int language plpgsql security definer set search_path = public as $$
declare r record; n int := 0;
begin
  for r in select * from mb_requests where status = 'open' and expires_at < now() for update skip locked loop
    update mb_requests set status = 'expired' where id = r.id;
    if r.carry_amount > 0 then perform mb_release_held(r.from_booking); end if;
    perform mb_notify(r.customer_id, 'No therapist found 😞', 'Sorry, no therapist took your ' || r.type_name || ' on ' || mb_when(r.start_at) || '.' ||
      case when r.carry_amount > 0 then ' Your payment is being fully refunded.' else ' Please try another time.' end, 'index.html');
    n := n + 1;
  end loop;
  for r in select id from mb_bookings where refund_status = 'held' and refund_hold_until < now() for update skip locked loop
    perform mb_release_held(r.id); n := n + 1;
  end loop;
  return n;
end $$;

-- 7. Booking with a code: also returns the real status ("pending" = request sent) --------------
create or replace function public.mb_create_booking_v3(p_service bigint, p_start timestamptz, p_address text,
                                                       p_area text, p_phone text, p_notes text default '',
                                                       p_payment text default 'cash', p_code text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare r jsonb; b mb_bookings;
begin
  perform set_config('mb.promo_code', left(trim(coalesce(p_code,'')), 40), true);
  r := mb_create_booking_v2(p_service, p_start, p_address, p_area, p_phone, p_notes, p_payment);
  perform set_config('mb.promo_code', '', true);
  select * into b from mb_bookings where id = (r->>'id')::bigint;
  return r || jsonb_build_object('price', b.price, 'list_price', b.list_price, 'discount', b.discount, 'status', b.status,
                                 'deposit_amount', b.deposit_amount, 'discount_label', b.discount_label,
                                 'accept_deadline', b.created_at + make_interval(mins => mb_setting_int('accept_min', 15)));
end $$;

-- 8. Admin settings (adds the new booking-flow times) --------------------------------------------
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
  elsif p_key = 'pay_after_accept' then
    if v not in ('0','1') then raise exception 'Use 1 (on) or 0 (off).'; end if;
  else raise exception 'Unknown setting.'; end if;
  insert into mb_settings (key, value) values (p_key, v) on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('ok', true);
end $$;

-- 9. Permissions ---------------------------------------------------------------------------------
revoke all on function public.mb_bookings_request() from public, anon, authenticated;
revoke all on function public.mb_bookings_request_notify() from public, anon, authenticated;
revoke all on function public.mb_bookings_zz_accept() from public, anon, authenticated;
revoke all on function public.mb_bookings_waitlist() from public, anon, authenticated;
revoke all on function public.mb_req_service(public.mb_requests, uuid) from public, anon, authenticated;
revoke all on function public.mb_req_broadcast(public.mb_requests) from public, anon, authenticated;
revoke all on function public.mb_req_json(public.mb_requests) from public, anon, authenticated;
revoke all on function public.mb_release_held(bigint) from public, anon, authenticated;
revoke all on function public.mb_run_jobs_b() from public, anon, authenticated;
grant execute on function public.mb_held_slots(uuid, date, int, text) to anon, authenticated;
grant execute on function public.mb_any_slots(int, int, date, text, text, numeric) to anon, authenticated;
grant execute on function public.mb_price_range(int, int, text) to anon, authenticated;
revoke all on function public.mb_join_waitlist(uuid, timestamptz, int) from public, anon;
grant execute on function public.mb_join_waitlist(uuid, timestamptz, int) to authenticated;
revoke all on function public.mb_request_any(int, int, timestamptz, text, text, text, text, text, numeric, text, text) from public, anon;
grant execute on function public.mb_request_any(int, int, timestamptz, text, text, text, text, text, numeric, text, text) to authenticated;
revoke all on function public.mb_resend_booking(bigint, numeric) from public, anon;
grant execute on function public.mb_resend_booking(bigint, numeric) to authenticated;
revoke all on function public.mb_refund_now(bigint) from public, anon;
grant execute on function public.mb_refund_now(bigint) to authenticated;
revoke all on function public.mb_cancel_request(bigint) from public, anon;
grant execute on function public.mb_cancel_request(bigint) to authenticated;
revoke all on function public.mb_my_requests() from public, anon;
grant execute on function public.mb_my_requests() to authenticated;
revoke all on function public.mb_open_requests() from public, anon;
grant execute on function public.mb_open_requests() to authenticated;
revoke all on function public.mb_take_request(bigint) from public, anon;
grant execute on function public.mb_take_request(bigint) to authenticated;
revoke all on function public.mb_create_booking_v3(bigint, timestamptz, text, text, text, text, text, text) from public, anon;
grant execute on function public.mb_create_booking_v3(bigint, timestamptz, text, text, text, text, text, text) to authenticated;
revoke all on function public.mb_admin_save_setting2(text, text) from public, anon;
grant execute on function public.mb_admin_save_setting2(text, text) to authenticated;

select case when exists (select 1 from pg_trigger where tgname = 'mb_bookings_zz_accept')
             and exists (select 1 from pg_proc where proname = 'mb_take_request')
             and exists (select 1 from pg_proc where proname = 'mb_run_jobs_b') then 1 else 0 end as ok;
