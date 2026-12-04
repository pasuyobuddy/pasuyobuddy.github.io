-- =====================================================================
-- Mira Wellness - cancellation rules, GPS arrival and no-show review v1.26 (2026-12-04)
--
-- What it does:
--   * TIERED customer cancellation fees (after the therapist accepted):
--       more than 24 h before: 0% | 3 to 24 h before: 25% | less than 3 h: 50% |
--       therapist on the way: 75% | confirmed no-show: 100%        (all Admin settings)
--   * Therapist taps "I've arrived": the GPS point is saved (once, no tracking), the customer is told.
--     If the customer saved a location, the distance is checked (radius 150 m).
--   * NO-SHOW: only after arrival + 15 min wait + a contact attempt (chat or call tap) + GPS not far away.
--     The report HOLDS the money. The customer can dispute for 24 h. Admin decides in Admin > Disputes
--     (approve = fee, reject = refund, reject + strike). After 24 h with no dispute: auto approve when
--     the evidence is good, otherwise auto refund.
--   * Cash no-show: the part not collected becomes an unpaid amount; the customer can't book until it is cleared.
--   * 2 approved no-shows in 60 days pause a customer's new requests.
--   * False claims: warning first, strike from the 2nd bad-faith rejection in 30 days.
--   * The customer can save a GPS point at booking (optional, "Use my current location").
--
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- Needs v1.25 first.
-- =====================================================================

-- 1. Settings (the old defaults 20 / 50 / 50 become 25 / 75 / 100; custom values are kept) ----------------
insert into public.mb_settings (key, value) values
  ('cancel_fee_early_pct', '0'), ('cancel_fee_late_pct', '50'),
  ('cancel_early_hours', '24'), ('cancel_late_hours', '3'),
  ('noshow_wait_min', '15'), ('dispute_hours', '24'), ('arrival_radius_m', '150'),
  ('customer_noshow_limit', '2'), ('false_claim_strike_after', '2')
on conflict (key) do nothing;
update public.mb_settings set value = '25' where key = 'cancel_fee_accepted_pct' and value = '20';
update public.mb_settings set value = '75' where key = 'cancel_fee_onway_pct' and value = '50';
update public.mb_settings set value = '100' where key = 'noshow_fee_pct' and value = '50';

-- =====================================================================
-- 2. New tables and columns
-- =====================================================================
alter table public.mb_bookings add column if not exists cust_lat numeric(9,6);
alter table public.mb_bookings add column if not exists cust_lng numeric(9,6);
alter table public.mb_bookings add column if not exists arrived_at timestamptz;
alter table public.mb_bookings add column if not exists arrived_lat numeric(9,6);
alter table public.mb_bookings add column if not exists arrived_lng numeric(9,6);
alter table public.mb_bookings add column if not exists arrived_acc int;
alter table public.mb_bookings add column if not exists arrived_dist_m int;
alter table public.mb_bookings add column if not exists arrived_ok boolean;
alter table public.mb_bookings add column if not exists noshow_status text not null default '';
alter table public.mb_profiles add column if not exists owed_amount numeric(10,2) not null default 0;

create table if not exists public.mb_contact_log (
  id          bigserial primary key,
  booking_id  bigint not null references public.mb_bookings(id) on delete cascade,
  user_id     uuid not null,
  kind        text not null,
  created_at  timestamptz not null default now()
);
create index if not exists mb_contact_log_b on public.mb_contact_log (booking_id, created_at);

create table if not exists public.mb_disputes (
  id                  bigserial primary key,
  booking_id          bigint not null unique references public.mb_bookings(id) on delete cascade,
  therapist_id        uuid not null,
  customer_id         uuid not null,
  status              text not null default 'open' check (status in ('open','approved','rejected')),
  claimed_at          timestamptz not null default now(),
  customer_note       text not null default '',
  customer_disputed_at timestamptz,
  decision            text not null default '',
  admin_note          text not null default '',
  decided_at          timestamptz,
  decided_by          uuid,
  auto                boolean not null default false,
  owed                numeric(10,2) not null default 0,
  owed_paid           boolean not null default false
);
alter table public.mb_contact_log enable row level security;
alter table public.mb_disputes enable row level security;
revoke all on public.mb_contact_log, public.mb_disputes from public, anon, authenticated;

-- =====================================================================
-- 3. Helpers
-- =====================================================================
create or replace function public.mb_distance_m(lat1 numeric, lng1 numeric, lat2 numeric, lng2 numeric)
returns int language sql immutable as $$
  select round(6371000 * 2 * asin(sqrt(
    power(sin(radians((lat2 - lat1) / 2)), 2) +
    cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians((lng2 - lng1) / 2)), 2))))::int;
$$;

-- did the therapist try to reach the customer after arriving? (chat message or call / text tap)
create or replace function public.mb_contact_attempts(b public.mb_bookings)
returns int language sql stable security definer set search_path = public as $$
  select (select count(*) from mb_messages m where m.booking_id = b.id and m.sender_id = b.therapist_id and m.created_at >= coalesce(b.arrived_at, b.start_at))::int
       + (select count(*) from mb_contact_log c where c.booking_id = b.id and c.user_id = b.therapist_id and c.created_at >= coalesce(b.arrived_at, b.start_at))::int;
$$;

-- =====================================================================
-- 4. Customer: where the massage is (optional GPS point)
-- =====================================================================
create or replace function public.mb_set_booking_location(p_booking bigint, p_lat numeric, p_lng numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login();
begin
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then raise exception 'Invalid location.'; end if;
  update mb_bookings set cust_lat = round(p_lat, 6), cust_lng = round(p_lng, 6)
   where id = p_booking and customer_id = v_uid and status not in ('completed','cancelled','declined');
  return jsonb_build_object('ok', found);
end $$;

-- =====================================================================
-- 5. Therapist: "I've arrived" (saves the GPS point once) + contact taps
-- =====================================================================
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
      coalesce((select display_name from mb_therapists where id = v_uid), 'Your therapist') || ' is at your address now. Please answer the call or come out. Tap to chat or call.', 'index.html#bookings');
  end if;
  return jsonb_build_object('ok', true, 'gps', v_has, 'verified', v_ok, 'distance_m', v_dist, 'radius_m', v_radius);
end $$;

create or replace function public.mb_log_contact(p_booking bigint, p_kind text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login();
begin
  if not exists (select 1 from mb_bookings where id = p_booking and (therapist_id = v_uid or customer_id = v_uid)) then raise exception 'Booking not found.'; end if;
  insert into mb_contact_log (booking_id, user_id, kind) values (p_booking, v_uid, left(coalesce(p_kind, 'call'), 12));
  return jsonb_build_object('ok', true);
end $$;

-- =====================================================================
-- 6. Customer no-show: the claim HOLDS the money, then a review decides
-- =====================================================================
create or replace function public.mb_report_no_show(p_booking bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); b mb_bookings; v_wait int := mb_setting_int('noshow_wait_min', 15); v_hrs int := mb_setting_int('dispute_hours', 24); v_id bigint;
begin
  select * into b from mb_bookings where id = p_booking and therapist_id = v_uid for update;
  if not found then raise exception 'Booking not found.'; end if;
  if b.status not in ('confirmed','on_the_way') then raise exception 'This step is not allowed right now.'; end if;
  if b.arrived_at is null then raise exception 'Please tap "I''ve arrived" first, when you are at the address.'; end if;
  if b.arrived_ok is false then raise exception 'Your location is not at the booking address. Please go to the address, or contact support.'; end if;
  if now() < b.arrived_at + make_interval(mins => v_wait) then
    raise exception 'Please wait until % (% minutes after you arrived).', to_char((b.arrived_at + make_interval(mins => v_wait)) at time zone 'Asia/Manila', 'FMHH12:MI AM'), v_wait;
  end if;
  if mb_contact_attempts(b) = 0 then raise exception 'Please try to reach the customer first: send a message in the app or tap the call button. Then report the no-show.'; end if;
  update mb_bookings set status = 'cancelled', cancelled_by = 'customer', cancel_reason = 'Customer no-show (under review)', noshow_status = 'claimed', updated_at = now() where id = b.id;
  insert into mb_disputes (booking_id, therapist_id, customer_id) values (b.id, b.therapist_id, b.customer_id) on conflict (booking_id) do nothing returning id into v_id;
  perform mb_notify(b.customer_id, 'Your therapist reported a no-show',
    'Your therapist waited at the address for ' || mb_when(b.start_at) || ' and could not reach you. If this is a mistake, open Bookings and tap "Dispute" within ' || v_hrs || ' hours.', 'index.html#bookings');
  perform mb_notify(a.user_id, '🚩 No-show to review', 'Booking #' || b.id || ' (' || b.type_name || ', ' || mb_when(b.start_at) || '). Money is on hold. Review in Admin > Disputes.', 'admin.html#disputes')
    from mb_admins a;
  return jsonb_build_object('ok', true, 'dispute', v_id);
end $$;

create or replace function public.mb_dispute_noshow(p_booking bigint, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); d mb_disputes;
begin
  select * into d from mb_disputes where booking_id = p_booking and customer_id = v_uid for update;
  if not found or d.status <> 'open' then raise exception 'This report is already closed.'; end if;
  if length(trim(coalesce(p_note, ''))) < 5 then raise exception 'Please write what happened (at least a few words).'; end if;
  update mb_disputes set customer_note = left(trim(p_note), 500), customer_disputed_at = now() where id = d.id;
  perform mb_notify(a.user_id, '🚩 Customer disputed a no-show', 'Booking #' || p_booking || ': ' || left(trim(p_note), 120), 'admin.html#disputes') from mb_admins a;
  perform mb_notify(d.therapist_id, 'The customer disputed the no-show', 'Mira Wellness will review the evidence (arrival, chat and call attempts) and decide.', 'therapist.html#bookings');
  return jsonb_build_object('ok', true);
end $$;

-- the decision itself (used by admin and by the 24 h job)
create or replace function public.mb_resolve_dispute(p_id bigint, p_decision text, p_note text, p_auto boolean, p_actor uuid)
returns void language plpgsql security definer set search_path = public as $$
declare d mb_disputes; b mb_bookings; v_pct int := mb_setting_int('noshow_fee_pct', 100); v_fee numeric; v_paid numeric; v_owed numeric := 0; v_share numeric; v_t numeric;
begin
  select * into d from mb_disputes where id = p_id for update;
  if not found or d.status <> 'open' then raise exception 'This dispute was already decided.'; end if;
  select * into b from mb_bookings where id = d.booking_id for update;
  if p_decision = 'approve' then
    perform mb_queue_refund(b.id, 100 - v_pct, 'Customer no-show', true);
    v_fee := round(b.price * v_pct / 100.0, 2);
    v_paid := case when b.paid_at is not null then (case when b.payment_method = 'gcash' then b.price else b.deposit_amount end) else 0 end;
    v_owed := greatest(0, v_fee - v_paid);
    update mb_bookings set noshow_status = 'approved', cancel_reason = 'Customer no-show', updated_at = now() where id = b.id;
    update mb_disputes set status = 'approved', decision = p_decision, admin_note = left(coalesce(p_note, ''), 300), decided_at = now(), decided_by = p_actor, auto = p_auto, owed = v_owed where id = d.id;
    if v_owed > 0 then update mb_profiles set owed_amount = owed_amount + v_owed where id = b.customer_id; end if;
    perform mb_notify(b.customer_id, 'No-show fee applied',
      'Your ' || b.type_name || ' on ' || mb_when(b.start_at) || ' was marked as a no-show. Fee: ₱' || to_char(v_fee, 'FM999,999') || ' (' || v_pct || '%).' ||
      case when v_owed > 0 then ' ₱' || to_char(v_owed, 'FM999,999') || ' is still unpaid: you can book again after you pay it (contact support).' else '' end, 'index.html#bookings');
    perform mb_notify(b.therapist_id, 'No-show approved ✅', 'The no-show was confirmed.' || case when b.therapist_fee_share > 0 then ' ₱' || to_char(b.therapist_fee_share, 'FM999,999.00') || ' was added to your wallet.' else '' end, 'therapist.html#bookings');
  else
    perform mb_queue_refund(b.id, 100, 'No-show claim not confirmed', false);
    update mb_bookings set noshow_status = 'rejected', cancel_reason = 'No-show report not confirmed', updated_at = now() where id = b.id;
    update mb_disputes set status = 'rejected', decision = p_decision, admin_note = left(coalesce(p_note, ''), 300), decided_at = now(), decided_by = p_actor, auto = p_auto where id = d.id;
    perform mb_notify(b.customer_id, 'No-show report not confirmed', 'Good news: no fee. ' || case when b.paid_at is not null then 'Your payment is being fully refunded.' else '' end, 'index.html#bookings');
    perform mb_notify(b.therapist_id, 'No-show report not confirmed', coalesce(nullif(trim(p_note), ''), 'Mira Wellness could not confirm the no-show from the evidence.'), 'therapist.html#bookings');
  end if;
end $$;

create or replace function public.mb_admin_decide_dispute(p_id bigint, p_decision text, p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare d mb_disputes; v_prev int; v_after int := mb_setting_int('false_claim_strike_after', 2);
begin
  perform mb_require_admin();
  if p_decision not in ('approve', 'reject', 'reject_strike') then raise exception 'Unknown decision.'; end if;
  select * into d from mb_disputes where id = p_id;
  if not found then raise exception 'Dispute not found.'; end if;
  perform mb_resolve_dispute(p_id, case when p_decision = 'approve' then 'approve' else p_decision end, p_note, false, auth.uid());
  if p_decision = 'reject_strike' then
    select count(*) into v_prev from mb_disputes x where x.therapist_id = d.therapist_id and x.decision = 'reject_strike' and x.id <> d.id and x.decided_at > now() - interval '30 days';
    if v_prev + 1 >= v_after then
      perform mb_admin_add_strike(d.therapist_id, 1, 'False no-show claim, booking #' || d.booking_id);
    else
      perform mb_notify(d.therapist_id, '⚠️ Warning: no-show claim', 'Your no-show report could not be confirmed. Please only report a no-show when you are at the address and tried to reach the customer. The next false claim in 30 days gives a strike.', 'therapist.html#bookings');
    end if;
  end if;
  return mb_admin_disputes();
end $$;

-- the review list with all the evidence
create or replace function public.mb_admin_disputes()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return jsonb_build_object(
    'owed', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'phone', p.phone, 'email', p.email, 'owed', p.owed_amount) order by p.owed_amount desc), '[]') from mb_profiles p where p.owed_amount > 0),
    'disputes', (select coalesce(jsonb_agg(jsonb_build_object(
      'id', d.id, 'status', d.status, 'decision', d.decision, 'claimed_at', d.claimed_at, 'customer_note', d.customer_note, 'customer_disputed_at', d.customer_disputed_at,
      'admin_note', d.admin_note, 'decided_at', d.decided_at, 'auto', d.auto, 'owed', d.owed, 'owed_paid', d.owed_paid, 'deadline', d.claimed_at + make_interval(hours => mb_setting_int('dispute_hours', 24)),
      'booking', jsonb_build_object('id', b.id, 'type_name', b.type_name, 'start_at', b.start_at, 'address', b.address, 'area', b.area, 'price', b.price, 'payment_method', b.payment_method, 'deposit_amount', b.deposit_amount, 'paid', b.paid_at is not null),
      'therapist', (select display_name from mb_therapists where id = d.therapist_id),
      'customer', (select jsonb_build_object('name', full_name, 'phone', phone, 'noshows', (select count(*) from mb_disputes z where z.customer_id = d.customer_id and z.status = 'approved' and z.decided_at > now() - interval '60 days')) from mb_profiles where id = d.customer_id),
      'arrival', jsonb_build_object('at', b.arrived_at, 'gps', b.arrived_lat is not null, 'ok', b.arrived_ok, 'distance_m', b.arrived_dist_m, 'acc', b.arrived_acc, 'lat', b.arrived_lat, 'lng', b.arrived_lng, 'cust_lat', b.cust_lat, 'cust_lng', b.cust_lng),
      'contacts', (select coalesce(jsonb_agg(jsonb_build_object('kind', c.kind, 'at', c.created_at, 'by', case when c.user_id = d.therapist_id then 'therapist' else 'customer' end) order by c.created_at), '[]') from mb_contact_log c where c.booking_id = b.id),
      'messages', (select coalesce(jsonb_agg(jsonb_build_object('by', case when m.sender_id = d.therapist_id then 'therapist' else 'customer' end, 'body', m.body, 'at', m.created_at) order by m.id), '[]') from mb_messages m where m.booking_id = b.id)
    ) order by (d.status = 'open') desc, d.claimed_at desc), '[]')
    from mb_disputes d join mb_bookings b on b.id = d.booking_id where d.status = 'open' or d.decided_at > now() - interval '30 days'));
end $$;

-- admin: the customer paid what they owed -> the therapist gets their share
create or replace function public.mb_admin_clear_owed(p_user uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare d record; v_share int := mb_setting_int('fee_therapist_share_pct', 80);
begin
  perform mb_require_admin();
  for d in select * from mb_disputes where customer_id = p_user and owed > 0 and not owed_paid for update loop
    perform mb_wallet_move(d.therapist_id, 'adjust', round(d.owed * v_share / 100.0, 2), 0, null, null, 'No-show fee collected, booking #' || d.booking_id, auth.uid());
    update mb_disputes set owed_paid = true where id = d.id;
  end loop;
  update mb_profiles set owed_amount = 0 where id = p_user;
  perform mb_notify(p_user, 'Thank you ✅', 'Your unpaid fee was settled. You can book again.', 'index.html');
  return mb_admin_disputes();
end $$;

-- customers: the app asks the right things (tiers, hold)
create or replace function public.mb_booking_tiers()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('early_h', mb_setting_int('cancel_early_hours', 24), 'late_h', mb_setting_int('cancel_late_hours', 3),
    'early', mb_setting_int('cancel_fee_early_pct', 0), 'mid', mb_setting_int('cancel_fee_accepted_pct', 25), 'late', mb_setting_int('cancel_fee_late_pct', 50),
    'onway', mb_setting_int('cancel_fee_onway_pct', 75), 'noshow', mb_setting_int('noshow_fee_pct', 100));
$$;

-- 7. Updated functions (same as before + the new rules) -------------------------------------------------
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
    v_pct := case b.status when 'pending' then 100
      when 'confirmed' then 100 - (case when extract(epoch from (b.start_at - now())) / 3600 > mb_setting_int('cancel_early_hours', 24) then mb_setting_int('cancel_fee_early_pct', 0)
                                        when extract(epoch from (b.start_at - now())) / 3600 > mb_setting_int('cancel_late_hours', 3) then mb_setting_int('cancel_fee_accepted_pct', 25)
                                        else mb_setting_int('cancel_fee_late_pct', 50) end)
      when 'on_the_way' then 100 - mb_setting_int('cancel_fee_onway_pct', 75) else 100 end;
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
  if coalesce((select owed_amount from mb_profiles where id = new.customer_id), 0) > 0 then
    raise exception 'You have an unpaid no-show fee (₱%). Please contact support to settle it, then you can book again.', (select owed_amount from mb_profiles where id = new.customer_id)::int;
  end if;
  if (select count(*) from mb_disputes d where d.customer_id = new.customer_id and d.status = 'approved' and d.decided_at > now() - interval '60 days') >= mb_setting_int('customer_noshow_limit', 2) then
    raise exception 'Your account is paused after repeated no-shows. Please contact support.';
  end if;
  return new;
end $$;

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
  -- no-show reports older than 24 h without a customer dispute: good evidence = approved, otherwise refunded
  for r in select d.id, b.arrived_ok, b.arrived_at, mb_contact_attempts(b) as contacts
           from mb_disputes d join mb_bookings b on b.id = d.booking_id
           where d.status = 'open' and d.customer_disputed_at is null and d.claimed_at < now() - make_interval(hours => mb_setting_int('dispute_hours', 24)) loop
    perform mb_resolve_dispute(r.id, case when r.arrived_at is not null and r.arrived_ok is not false and r.contacts > 0 then 'approve' else 'reject' end,
                               'Decided automatically after the review time.', true, null);
    n := n + 1;
  end loop;
  return n;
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
    'show_commission_note',    coalesce((select value from mb_settings where key = 'show_commission_note'), '1'));
$$;

-- permissions ---------------------------------------------------------------------------------
revoke all on function public.mb_distance_m(numeric, numeric, numeric, numeric) from public, anon, authenticated;
revoke all on function public.mb_contact_attempts(public.mb_bookings) from public, anon, authenticated;
revoke all on function public.mb_resolve_dispute(bigint, text, text, boolean, uuid) from public, anon, authenticated;
revoke all on function public.mb_set_booking_location(bigint, numeric, numeric) from public, anon;
grant execute on function public.mb_set_booking_location(bigint, numeric, numeric) to authenticated;
revoke all on function public.mb_arrived(bigint, numeric, numeric, numeric) from public, anon;
grant execute on function public.mb_arrived(bigint, numeric, numeric, numeric) to authenticated;
revoke all on function public.mb_log_contact(bigint, text) from public, anon;
grant execute on function public.mb_log_contact(bigint, text) to authenticated;
revoke all on function public.mb_report_no_show(bigint) from public, anon;
grant execute on function public.mb_report_no_show(bigint) to authenticated;
revoke all on function public.mb_dispute_noshow(bigint, text) from public, anon;
grant execute on function public.mb_dispute_noshow(bigint, text) to authenticated;
revoke all on function public.mb_admin_decide_dispute(bigint, text, text) from public, anon;
grant execute on function public.mb_admin_decide_dispute(bigint, text, text) to authenticated;
revoke all on function public.mb_admin_disputes() from public, anon;
grant execute on function public.mb_admin_disputes() to authenticated;
revoke all on function public.mb_admin_clear_owed(uuid) from public, anon;
grant execute on function public.mb_admin_clear_owed(uuid) to authenticated;
grant execute on function public.mb_booking_tiers() to anon, authenticated;
grant execute on function public.mb_public_settings() to anon, authenticated;
revoke all on function public.mb_cancel_booking(bigint, text) from public, anon;
grant execute on function public.mb_cancel_booking(bigint, text) to authenticated;
revoke all on function public.mb_admin_save_setting2(text, text) from public, anon;
grant execute on function public.mb_admin_save_setting2(text, text) to authenticated;

select case when exists (select 1 from pg_proc where proname = 'mb_arrived')
             and exists (select 1 from pg_proc where proname = 'mb_admin_decide_dispute')
             and (select pg_get_functiondef(p.oid) like '%cancel_late_hours%' from pg_proc p where p.proname = 'mb_cancel_booking') then 1 else 0 end as ok;
