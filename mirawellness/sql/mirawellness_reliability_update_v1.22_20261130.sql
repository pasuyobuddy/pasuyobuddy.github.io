-- =====================================================================
-- Mira Wellness - therapist reliability (Part A) v1.22 (2026-11-30)
--
-- What it does:
--   * ONLINE / OFFLINE: therapists can go offline (today, until a date, or until
--     they switch back). Offline therapists are hidden and get no new bookings.
--   * HOLIDAYS: days off for a date range in one step (warns about accepted bookings).
--   * TRAFFIC-AWARE TRAVEL TIME between bookings: same city / different city /
--     rush hour (weekdays 7-10 AM and 4-8 PM by default). All Admin settings.
--   * CANCELLATION STRIKES: a therapist who cancels an ACCEPTED booking gets
--       > 24 h before: warning only | within 24 h: 1 strike | within 3 h or "on the way": 2 strikes
--     In 30 days: 3 strikes = 3 days suspended, 5 = 14 days, 7 = account on hold (admin decides).
--     If the customer had paid: the PayMongo refund fee is charged to the therapist's wallet.
--     With a strike: an apology voucher (default ₱100) for the customer, paid by the therapist.
--   * Admin: excuse strikes (penalty money returned), lift suspensions, add a strike, settings.
--   * Therapists confirm the new rules once in the app.
--
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- Needs v1.21 (vouchers) to be run first.
-- =====================================================================

-- 1. Columns, tables, settings ------------------------------------------------
alter table public.mb_therapists add column if not exists offline_until timestamptz;
alter table public.mb_therapists add column if not exists suspended_until timestamptz;
alter table public.mb_therapists add column if not exists rules_version text not null default '';
alter table public.mb_vouchers add column if not exists only_user uuid references public.mb_profiles(id) on delete cascade;

create table if not exists public.mb_strikes (
  id            bigserial primary key,
  therapist_id  uuid not null references public.mb_therapists(id) on delete cascade,
  booking_id    bigint references public.mb_bookings(id) on delete set null,
  points        int not null check (points between 0 and 5),
  reason        text not null default '',
  penalty       numeric(10,2) not null default 0,
  excused       boolean not null default false,
  excused_note  text not null default '',
  created_at    timestamptz not null default now()
);
create index if not exists mb_strikes_t on public.mb_strikes (therapist_id, created_at desc);
alter table public.mb_strikes enable row level security;
revoke all on public.mb_strikes from public, anon, authenticated;

-- wallet: allow a 'penalty' line
alter table public.mb_wallet_tx drop constraint if exists mb_wallet_tx_kind_check;
alter table public.mb_wallet_tx add constraint mb_wallet_tx_kind_check check (kind in ('opening','welcome','topup','commission','earning','fee_share',
  'withdraw','withdraw_back','free_expired','adjust','penalty'));

insert into public.mb_settings (key, value) values
  ('travel_same_min', '60'), ('travel_diff_min', '90'), ('travel_rush_min', '120'), ('rush_hours', '7-10,16-20'),
  ('strike_window_days', '30'), ('strike_s1_points', '3'), ('strike_s1_days', '3'), ('strike_s2_points', '5'), ('strike_s2_days', '14'),
  ('strike_hold_points', '7'), ('apology_amount', '100'), ('refund_fee_pct', '2.5')
on conflict (key) do nothing;

create or replace function public.mb_setting_num(p_key text, p_default numeric)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce((select nullif(value,'')::numeric from mb_settings where key = p_key and value ~ '^[0-9]+(\.[0-9]+)?$'), p_default);
$$;

-- 2. Availability helpers --------------------------------------------------------
-- first moment the therapist can take bookings (offline / suspended push it later)
create or replace function public.mb_th_free_from(p_therapist uuid)
returns timestamptz language sql stable security definer set search_path = public as $$
  select greatest(coalesce(offline_until, '-infinity'::timestamptz), coalesce(suspended_until, '-infinity'::timestamptz))
  from mb_therapists where id = p_therapist;
$$;
-- shown in the customer lists right now?
create or replace function public.mb_th_open(p_therapist uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(mb_th_free_from(p_therapist) <= now(), true);
$$;

-- minutes of travel after a booking that ends at p_end (from city a to city b)
create or replace function public.mb_travel_min(p_end timestamptz, p_a text, p_b text)
returns int language plpgsql stable security definer set search_path = public as $$
declare
  v_local timestamp := p_end at time zone 'Asia/Manila';
  v_h numeric := extract(hour from v_local) + extract(minute from v_local) / 60.0;
  v_rush boolean := false; r text;
  v_base int;
begin
  v_base := case when coalesce(p_a,'') = '' or coalesce(p_b,'') = '' or lower(p_a) = lower(p_b)
                 then mb_setting_num('travel_same_min', 60) else mb_setting_num('travel_diff_min', 90) end;
  if extract(isodow from v_local) <= 5 then
    foreach r in array string_to_array(coalesce((select value from mb_settings where key = 'rush_hours'), ''), ',') loop
      if r ~ '^\s*\d{1,2}\s*-\s*\d{1,2}\s*$' and v_h >= split_part(r,'-',1)::numeric and v_h < split_part(r,'-',2)::numeric then v_rush := true; end if;
    end loop;
  end if;
  return greatest(v_base, case when v_rush then mb_setting_num('travel_rush_min', 120)::int else 0 end);
end $$;

-- does a new booking [p_start, p_end) in city p_area clash with the therapist's other bookings (incl. travel)?
create or replace function public.mb_slot_conflict(p_therapist uuid, p_start timestamptz, p_end timestamptz, p_area text, p_skip bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from mb_bookings b
    where b.therapist_id = p_therapist and b.id is distinct from p_skip
      and mb_booking_active(b.status, b.created_at)
      and b.start_at < p_end + make_interval(mins => mb_travel_min(p_end, p_area, b.area))
      and b.end_at + make_interval(mins => mb_travel_min(b.end_at, b.area, p_area)) > p_start);
$$;

drop function if exists public.mb_get_slots(uuid, date, int);

-- 3. Customer lists hide offline / suspended therapists; free times use travel time (same as v1.17/v1.18 + the new checks)
create or replace function public.mb_list_therapists(p_type int default null, p_gender text default null,
                                                     p_area text default null, p_sort text default 'rating')
returns jsonb language sql stable security definer set search_path = public as $$
  with t as (
    select th.*,
      (select min(price) from mb_services s join mb_massage_types mt on mt.id = s.type_id and mt.active
        where s.therapist_id = th.id and s.active and (p_type is null or s.type_id = p_type)) as min_price,
      (select coalesce(jsonb_agg(distinct mt.name), '[]') from mb_services s join mb_massage_types mt on mt.id = s.type_id and mt.active
        where s.therapist_id = th.id and s.active) as types
    from mb_therapists th
    where th.status = 'approved' and mb_th_open(th.id)
      and (p_gender is null or p_gender = '' or th.gender = p_gender)
      and (p_area is null or p_area = '' or th.area = p_area or p_area = any(th.service_areas))
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', id, 'display_name', display_name, 'gender', gender, 'area', area,
      'service_areas', to_jsonb(service_areas),
      'photo_url', photo_url, 'rating_avg', rating_avg, 'rating_count', rating_count,
      'experience_years', experience_years, 'min_price', min_price, 'types', types,
      'bio', left(bio, 140))
    order by
      case when p_area is not null and p_area <> '' and area = p_area then 0 else 1 end,
      case when p_sort = 'price' then min_price end asc nulls last,
      case when p_sort <> 'price' then rating_avg end desc nulls last,
      rating_count desc, display_name), '[]')
  from t where min_price is not null;
$$;

create or replace function public.mb_area_counts(p_type int default null, p_gender text default null)
returns jsonb language sql stable security definer set search_path = public as $$
  with th as (
    select t.id, t.area, t.service_areas from mb_therapists t
    where t.status = 'approved' and mb_th_open(t.id)
      and (p_gender is null or p_gender = '' or t.gender = p_gender)
      and exists (select 1 from mb_services s join mb_massage_types mt on mt.id = s.type_id and mt.active
                  where s.therapist_id = t.id and s.active and (p_type is null or s.type_id = p_type))
  ), a as (
    select id, area as city from th where area <> ''
    union
    select id, unnest(service_areas) from th
  )
  select jsonb_build_object(
    'total', (select count(*) from th),
    'areas', coalesce((select jsonb_agg(jsonb_build_object('area', city, 'n', n) order by city)
                       from (select city, count(distinct id) as n from a group by city) z), '[]'));
$$;

create or replace function public.mb_type_summary(p_area text default null)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', mt.id, 'name', mt.name, 'description', mt.description, 'image_url', mt.image_url,
      'min_price', x.min_price, 'min_duration', x.min_dur, 'therapists', x.n, 'rating', x.rating)
    order by mt.sort, mt.name), '[]')
  from mb_massage_types mt
  join lateral (
    select min(s.price) as min_price,
           (array_agg(s.duration_min order by s.price, s.duration_min))[1] as min_dur,
           count(distinct th.id) as n,
           round(avg(th.rating_avg) filter (where th.rating_count > 0)::numeric, 1) as rating
    from mb_services s join mb_therapists th on th.id = s.therapist_id and th.status = 'approved' and mb_th_open(th.id)
    where s.type_id = mt.id and s.active
      and (p_area is null or p_area = '' or th.area = p_area or p_area = any(th.service_areas))
  ) x on true
  where mt.active and x.n > 0;
$$;

create or replace function public.mb_get_slots(p_therapist uuid, p_date date, p_duration int, p_area text default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  v_step   int := mb_setting_int('slot_step_min', 30);
  v_lead   int := mb_setting_int('lead_min', 120);
  v_days   int := mb_setting_int('booking_days', 14);
  v_today  date := (now() at time zone 'Asia/Manila')::date;
  v_out    jsonb;
begin
  if p_date < v_today or p_date > v_today + v_days then return '[]'::jsonb; end if;
  if not exists (select 1 from mb_therapists where id = p_therapist and status = 'approved') then return '[]'::jsonb; end if;
  if exists (select 1 from mb_blocked_dates where therapist_id = p_therapist and day = p_date) then return '[]'::jsonb; end if;

  select coalesce(jsonb_agg(to_char(s.slot at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') order by s.slot), '[]')
  into v_out
  from (
    select distinct g.slot
    from mb_availability a,
         lateral generate_series(
           (p_date + a.start_time) at time zone 'Asia/Manila',
           ((p_date + a.end_time) at time zone 'Asia/Manila') - make_interval(mins => p_duration),
           make_interval(mins => v_step)) as g(slot)
    where a.therapist_id = p_therapist
      and a.weekday = extract(dow from p_date)::int
      and g.slot >= now() + make_interval(mins => v_lead)
      and g.slot >= mb_th_free_from(p_therapist)
      and not mb_slot_conflict(p_therapist, g.slot, g.slot + make_interval(mins => p_duration), p_area, null)
  ) s;
  return v_out;
end $$;

create or replace function public.mb_price_calc(p_customer uuid, p_service bigint, p_code text default '', p_skip bigint default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  s record; c record; pr record; v mb_vouchers;
  v_code text := upper(trim(coalesce(p_code,'')));
  v_list numeric; v_camp numeric := 0; v_camp_t numeric := 0; v_promo numeric := 0; v_vou numeric := 0;
  v_after numeric; v_floor numeric; v_label text := ''; v_vlabel text := ''; v_err text := '';
  v_cid bigint; v_pid bigint; v_vid bigint; v_new boolean := mb_is_new_customer(p_customer, p_skip);
  v_max numeric := coalesce(nullif((select value from mb_settings where key = 'promo_max_pct'),'')::numeric, 30);
begin
  select sv.id, sv.price, sv.therapist_id, sv.type_id into s from mb_services sv where sv.id = p_service;
  if not found then return null; end if;
  v_list := s.price;

  -- campaign the therapist joined (biggest discount)
  select cp.* into c from mb_campaigns cp join mb_campaign_members m on m.campaign_id = cp.id and m.therapist_id = s.therapist_id
   where cp.active and now() between cp.starts_at and cp.ends_at
   order by least(round(v_list * cp.pct / 100), coalesce(cp.max_off, 1e9)) desc limit 1;
  if found then
    v_camp := least(round(v_list * c.pct / 100), coalesce(c.max_off, 1e9));
    v_camp_t := round(v_camp * c.therapist_share / 100);
    v_cid := c.id;
  end if;

  -- therapist promo (automatic, or the code typed)
  select p.* into pr from mb_promos p
   where p.therapist_id = s.therapist_id and p.active and now() >= p.starts_at and (p.ends_at is null or now() < p.ends_at)
     and (cardinality(p.service_ids) = 0 or s.id = any(p.service_ids))
     and (not p.new_only or v_new)
     and (p.code = '' or upper(p.code) = v_code)
   order by least(p.pct, v_max) desc limit 1;
  if found then v_promo := round(v_list * least(pr.pct, v_max) / 100); end if;

  if v_promo > v_camp then
    v_camp := 0; v_camp_t := 0; v_cid := null; v_pid := pr.id;
    v_label := least(pr.pct, v_max)::numeric(5,0)::text || '% therapist promo';
  elsif v_camp > 0 then
    v_promo := 0; v_label := c.name;
  else
    v_promo := 0;
  end if;
  v_after := v_list - v_camp - v_promo;

  -- voucher (Mira Wellness)
  if v_code <> '' and (v_pid is null or upper(coalesce(pr.code,'')) <> v_code) then
    select * into v from mb_vouchers where upper(code) = v_code;
    if not found then
      if exists (select 1 from mb_promos where upper(code) = v_code and therapist_id <> s.therapist_id) then
        v_err := 'This code is for another therapist.';
      elsif exists (select 1 from mb_promos where upper(code) = v_code) then
        v_err := 'This promo code does not apply to this booking.';
      else v_err := 'Code not found. Please check the spelling.'; end if;
    elsif v.only_user is not null and v.only_user is distinct from p_customer then v_err := 'This voucher belongs to another customer.';
    elsif not v.active or (v.starts_at is not null and now() < v.starts_at) then v_err := 'This voucher is not active.';
    elsif v.ends_at is not null and now() >= v.ends_at then v_err := 'This voucher has expired.';
    elsif v_list < v.min_price then v_err := 'This voucher needs a booking of at least ₱' || to_char(v.min_price, 'FM999,999') || '.';
    elsif v.new_only and not v_new then v_err := 'This voucher is for new customers only.';
    elsif v.max_uses is not null and (select count(*) from mb_bookings b where b.voucher_id = v.id and b.id is distinct from p_skip and mb_booking_counts(b)) >= v.max_uses then
      v_err := 'This voucher is fully used.';
    elsif (select count(*) from mb_bookings b where b.voucher_id = v.id and b.customer_id = p_customer and b.id is distinct from p_skip and mb_booking_counts(b)) >= v.per_user then
      v_err := 'You already used this voucher.';
    else
      v_vou := case when v.kind = 'amount' then v.value else least(round(v_after * v.value / 100), coalesce(v.max_off, 1e9)) end;
      v_vid := v.id;
      v_vlabel := coalesce(nullif(v.title,''), v.code);
    end if;
  end if;

  -- never below ₱100 (or the list price if cheaper): the voucher shrinks first
  v_floor := least(v_list, 100);
  if v_after - v_vou < v_floor then v_vou := greatest(0, v_after - v_floor); end if;
  if v_vou = 0 then v_vid := null; else v_label := trim(both ' +' from v_label || ' + ' || v_vlabel); end if;

  return jsonb_build_object(
    'list_price', v_list,
    'campaign_off', v_camp, 'promo_off', v_promo, 'voucher_off', v_vou,
    'discount', v_camp + v_promo + v_vou,
    'discount_therapist', v_camp_t + v_promo,
    'discount_mira', (v_camp - v_camp_t) + v_vou,
    'price', v_list - v_camp - v_promo - v_vou,
    'campaign_id', v_cid, 'promo_id', v_pid, 'voucher_id', v_vid,
    'label', v_label, 'code_error', v_err,
    'code_ok', v_code <> '' and v_err = '');
end $$;

-- 4. Every new booking is checked again (offline, suspended, travel time) ----------------
create or replace function public.mb_bookings_travel_check()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.start_at < coalesce(mb_th_free_from(new.therapist_id), '-infinity') then
    raise exception 'Sorry, this therapist is not available at that time. Please choose another therapist or time.';
  end if;
  if mb_slot_conflict(new.therapist_id, new.start_at, new.end_at, new.area, null) then
    raise exception 'Sorry, this time was just taken. Please choose another time.';
  end if;
  return new;
end $$;
drop trigger if exists mb_bookings_travel_check on public.mb_bookings;
create trigger mb_bookings_travel_check before insert on public.mb_bookings
  for each row execute function public.mb_bookings_travel_check();

-- 5. Strikes ----------------------------------------------------------------------------
create or replace function public.mb_strike_points(p_therapist uuid)
returns int language sql stable security definer set search_path = public as $$
  select coalesce(sum(points), 0)::int from mb_strikes
  where therapist_id = p_therapist and not excused
    and created_at > now() - make_interval(days => mb_setting_int('strike_window_days', 30));
$$;

-- what cancelling this accepted booking would mean (points, fee, apology)
create or replace function public.mb_cancel_penalty(b public.mb_bookings)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_h numeric := extract(epoch from (b.start_at - now())) / 3600; v_pts int; v_paid numeric := 0; v_fee numeric := 0; v_apo numeric := 0;
begin
  if b.status not in ('confirmed','on_the_way') then return jsonb_build_object('points', 0, 'fee', 0, 'apology', 0, 'accepted', false); end if;
  v_pts := case when b.status = 'on_the_way' or v_h < 3 then 2 when v_h < 24 then 1 else 0 end;
  if b.paid_at is not null then v_paid := case when b.payment_method = 'gcash' then b.price else b.deposit_amount end; end if;
  v_fee := round(v_paid * mb_setting_num('refund_fee_pct', 2.5) / 100, 2);
  if v_pts > 0 then v_apo := mb_setting_num('apology_amount', 100); end if;
  return jsonb_build_object('points', v_pts, 'fee', v_fee, 'apology', v_apo, 'accepted', true, 'hours', round(v_h, 1));
end $$;

create or replace function public.mb_bookings_strike()
returns trigger language plpgsql security definer set search_path = public as $$
declare q jsonb; v_pts int; v_prev int; v_tot int; v_charge numeric; v_msg text; v_name text;
  s1p int := mb_setting_int('strike_s1_points', 3); s2p int := mb_setting_int('strike_s2_points', 5); hp int := mb_setting_int('strike_hold_points', 7);
begin
  if not (new.status = 'cancelled' and old.status in ('confirmed','on_the_way') and new.cancelled_by = 'therapist') then return null; end if;
  q := mb_cancel_penalty(old);
  v_pts := (q->>'points')::int;
  v_prev := mb_strike_points(new.therapist_id);
  v_charge := (q->>'fee')::numeric + (q->>'apology')::numeric;
  insert into mb_strikes (therapist_id, booking_id, points, reason, penalty)
  values (new.therapist_id, new.id, v_pts, left('Cancelled accepted booking #' || new.id || ': ' || coalesce(new.cancel_reason,''), 200), v_charge);
  if v_charge > 0 then
    perform mb_wallet_move(new.therapist_id, 'penalty', -v_charge, 0, new.id, null,
      'Cancellation penalty #' || new.id || case when (q->>'fee')::numeric > 0 then ' (refund fee ₱' || (q->>'fee') || ')' else '' end
        || case when (q->>'apology')::numeric > 0 then ' (apology ₱' || (q->>'apology')::numeric::int || ')' else '' end);
  end if;
  -- apology voucher for the customer
  if (q->>'apology')::numeric > 0 then
    insert into mb_vouchers (code, title, kind, value, min_price, ends_at, max_uses, per_user, active, only_user)
    values ('SORRY' || new.id, 'Apology voucher', 'amount', (q->>'apology')::numeric, 0, now() + interval '60 days', 1, 1, true, new.customer_id)
    on conflict do nothing;
    perform mb_notify(new.customer_id, 'We''re sorry 💚',
      'Here is a ₱' || (q->>'apology')::numeric::int || ' voucher for your next booking: code SORRY' || new.id || ' (valid 60 days).', 'index.html');
  end if;
  v_tot := v_prev + v_pts;
  if v_pts = 0 then
    v_msg := 'Warning: you cancelled an accepted booking. Next time, cancel at least 24 hours before or go Offline instead. No strike this time.';
  else
    v_msg := 'Strike: +' || v_pts || ' (now ' || v_tot || ' in the last ' || mb_setting_int('strike_window_days', 30) || ' days).';
    if v_charge > 0 then v_msg := v_msg || ' ₱' || to_char(v_charge, 'FM999,990.00') || ' was taken from your wallet.'; end if;
  end if;
  if v_tot >= hp and v_prev < hp then
    update mb_therapists set status = 'suspended' where id = new.therapist_id;
    v_msg := v_msg || ' Your account is ON HOLD. Mira Wellness will review it.';
    select display_name into v_name from mb_therapists where id = new.therapist_id;
    perform mb_notify(a.user_id, 'Therapist on hold: ' || coalesce(v_name,''), coalesce(v_name,'A therapist') || ' reached ' || v_tot || ' strikes. Please review.', 'admin.html#therapists') from mb_admins a;
  elsif v_tot >= s2p and v_prev < s2p then
    update mb_therapists set suspended_until = greatest(coalesce(suspended_until, now()), now() + make_interval(days => mb_setting_int('strike_s2_days', 14))) where id = new.therapist_id;
    v_msg := v_msg || ' You are suspended for ' || mb_setting_int('strike_s2_days', 14) || ' days (no new bookings).';
  elsif v_tot >= s1p and v_prev < s1p then
    update mb_therapists set suspended_until = greatest(coalesce(suspended_until, now()), now() + make_interval(days => mb_setting_int('strike_s1_days', 3))) where id = new.therapist_id;
    v_msg := v_msg || ' You are suspended for ' || mb_setting_int('strike_s1_days', 3) || ' days (no new bookings).';
  elsif v_pts > 0 and v_tot < s1p then
    v_msg := v_msg || ' At ' || s1p || ' strikes you will be suspended for ' || mb_setting_int('strike_s1_days', 3) || ' days.';
  end if;
  perform mb_notify(new.therapist_id, case when v_pts = 0 then '⚠️ Cancellation warning' else '⚠️ Cancellation strike' end, v_msg, 'therapist.html#home');
  return null;
end $$;
drop trigger if exists mb_bookings_strike on public.mb_bookings;
create trigger mb_bookings_strike after update of status on public.mb_bookings
  for each row execute function public.mb_bookings_strike();

-- 6. Therapist RPCs -------------------------------------------------------------------------
create or replace function public.mb_cancel_preview(p_booking bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); b mb_bookings;
begin
  select * into b from mb_bookings where id = p_booking and therapist_id = v_uid;
  if not found then raise exception 'Booking not found.'; end if;
  return mb_cancel_penalty(b) || jsonb_build_object('current', mb_strike_points(v_uid),
    'window_days', mb_setting_int('strike_window_days', 30),
    's1_points', mb_setting_int('strike_s1_points', 3), 's1_days', mb_setting_int('strike_s1_days', 3),
    's2_points', mb_setting_int('strike_s2_points', 5), 's2_days', mb_setting_int('strike_s2_days', 14),
    'hold_points', mb_setting_int('strike_hold_points', 7));
end $$;

create or replace function public.mb_my_reliability()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); t mb_therapists; v_done int; v_canc int;
begin
  select * into t from mb_therapists where id = v_uid;
  select count(*) filter (where status = 'completed'),
         count(*) filter (where status = 'cancelled' and cancelled_by = 'therapist' and exists (select 1 from mb_strikes s where s.booking_id = b.id))
    into v_done, v_canc from mb_bookings b where b.therapist_id = v_uid and b.created_at > now() - interval '90 days';
  return jsonb_build_object(
    'offline_until', case when t.offline_until > now() then t.offline_until end,
    'suspended_until', case when t.suspended_until > now() then t.suspended_until end,
    'status', t.status, 'rules_version', t.rules_version,
    'points', mb_strike_points(v_uid), 'window_days', mb_setting_int('strike_window_days', 30),
    's1_points', mb_setting_int('strike_s1_points', 3), 's1_days', mb_setting_int('strike_s1_days', 3),
    'reliability', case when v_done + v_canc = 0 then 100 else round(100.0 * v_done / (v_done + v_canc)) end,
    'strikes', (select coalesce(jsonb_agg(jsonb_build_object('points', s.points, 'reason', s.reason, 'penalty', s.penalty, 'excused', s.excused,
                  'created_at', s.created_at, 'expires_at', s.created_at + make_interval(days => mb_setting_int('strike_window_days', 30))) order by s.id desc), '[]')
                from mb_strikes s where s.therapist_id = v_uid and s.created_at > now() - make_interval(days => mb_setting_int('strike_window_days', 30))),
    'travel', jsonb_build_object('same', mb_setting_num('travel_same_min', 60), 'diff', mb_setting_num('travel_diff_min', 90),
                                 'rush', mb_setting_num('travel_rush_min', 120), 'rush_hours', (select value from mb_settings where key = 'rush_hours')));
end $$;

-- go offline (p_until: when to come back; 'infinity' = until I switch back; null = online now)
create or replace function public.mb_set_offline(p_until timestamptz)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist();
begin
  if p_until is not null and p_until <= now() then raise exception 'Please choose a time in the future.'; end if;
  update mb_therapists set offline_until = p_until where id = v_uid;
  return mb_my_reliability();
end $$;

-- holidays: days off for a date range; p_check = true only counts the accepted bookings in that range
create or replace function public.mb_add_holiday(p_from date, p_to date, p_reason text default '', p_check boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); v_n int;
begin
  if p_from is null or p_to is null or p_to < p_from then raise exception 'Please check the dates.'; end if;
  if p_from < (now() at time zone 'Asia/Manila')::date then raise exception 'Please choose future dates.'; end if;
  if p_to - p_from > 90 then raise exception 'Max 90 days at a time.'; end if;
  select count(*) into v_n from mb_bookings b where b.therapist_id = v_uid and b.status in ('confirmed','on_the_way','pending')
    and mb_booking_active(b.status, b.created_at)
    and (b.start_at at time zone 'Asia/Manila')::date between p_from and p_to;
  if p_check then return jsonb_build_object('bookings', v_n); end if;
  insert into mb_blocked_dates (therapist_id, day, reason)
  select v_uid, d::date, left(coalesce(p_reason,''),120) from generate_series(p_from, p_to, interval '1 day') d
  on conflict (therapist_id, day) do update set reason = excluded.reason;
  return mb_my_therapist() || jsonb_build_object('bookings_in_range', v_n);
end $$;

create or replace function public.mb_remove_holiday(p_from date, p_to date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist();
begin
  delete from mb_blocked_dates where therapist_id = v_uid and day between p_from and p_to;
  return mb_my_therapist();
end $$;

create or replace function public.mb_accept_therapist_rules(p_version text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist();
begin
  update mb_therapists set rules_version = left(coalesce(p_version,''), 20) where id = v_uid;
  return mb_my_reliability();
end $$;

-- customers: is a therapist available now?
create or replace function public.mb_therapist_status(p_id uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('available_from', case when mb_th_free_from(p_id) > now() then mb_th_free_from(p_id) end,
    'offline', coalesce((select offline_until > now() from mb_therapists where id = p_id), false));
$$;

-- 7. Admin -----------------------------------------------------------------------------------
create or replace function public.mb_admin_reliability()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return jsonb_build_object(
    'online', (select count(*) from mb_therapists t where t.status = 'approved' and mb_th_open(t.id)),
    'offline', (select count(*) from mb_therapists t where t.status = 'approved' and t.offline_until > now()),
    'suspended', (select count(*) from mb_therapists t where t.status = 'approved' and t.suspended_until > now()),
    'therapists', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.display_name, 'status', t.status,
        'offline_until', case when t.offline_until > now() then t.offline_until end,
        'suspended_until', case when t.suspended_until > now() then t.suspended_until end,
        'points', mb_strike_points(t.id),
        'strikes', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'points', s.points, 'reason', s.reason, 'penalty', s.penalty,
                    'excused', s.excused, 'excused_note', s.excused_note, 'created_at', s.created_at) order by s.id desc), '[]')
                    from mb_strikes s where s.therapist_id = t.id and s.created_at > now() - interval '90 days'))
      order by mb_strike_points(t.id) desc, t.display_name), '[]')
      from mb_therapists t where t.status in ('approved','suspended')
        and (t.offline_until > now() or t.suspended_until > now() or t.status = 'suspended'
             or exists (select 1 from mb_strikes s where s.therapist_id = t.id and s.created_at > now() - interval '90 days'))));
end $$;

create or replace function public.mb_admin_excuse_strike(p_id bigint, p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s mb_strikes;
begin
  perform mb_require_admin();
  select * into s from mb_strikes where id = p_id for update;
  if not found or s.excused then raise exception 'Strike not found or already excused.'; end if;
  update mb_strikes set excused = true, excused_note = left(coalesce(p_note,''),200) where id = p_id;
  if s.penalty > 0 then
    perform mb_wallet_move(s.therapist_id, 'adjust', s.penalty, 0, null, null, 'Penalty returned (strike excused)', auth.uid());
  end if;
  perform mb_notify(s.therapist_id, 'Strike removed ✅', 'Mira Wellness excused one strike.' || case when s.penalty > 0 then ' ₱' || to_char(s.penalty, 'FM999,990.00') || ' was returned to your wallet.' else '' end, 'therapist.html#home');
  return mb_admin_reliability();
end $$;

create or replace function public.mb_admin_lift_suspension(p_therapist uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  update mb_therapists set suspended_until = null, status = case when status = 'suspended' then 'approved' else status end where id = p_therapist;
  perform mb_notify(p_therapist, 'You can take bookings again 🟢', 'Your suspension was lifted. Please avoid cancelling accepted bookings.', 'therapist.html#home');
  return mb_admin_reliability();
end $$;

create or replace function public.mb_admin_add_strike(p_therapist uuid, p_points int, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_prev int; v_tot int;
begin
  perform mb_require_admin();
  if p_points not between 1 and 5 then raise exception 'Points must be 1 to 5.'; end if;
  if length(trim(coalesce(p_reason,''))) < 3 then raise exception 'Please write the reason.'; end if;
  v_prev := mb_strike_points(p_therapist);
  insert into mb_strikes (therapist_id, points, reason) values (p_therapist, p_points, left(p_reason, 200));
  v_tot := v_prev + p_points;
  if v_tot >= mb_setting_int('strike_hold_points', 7) and v_prev < mb_setting_int('strike_hold_points', 7) then
    update mb_therapists set status = 'suspended' where id = p_therapist;
  elsif v_tot >= mb_setting_int('strike_s2_points', 5) and v_prev < mb_setting_int('strike_s2_points', 5) then
    update mb_therapists set suspended_until = greatest(coalesce(suspended_until, now()), now() + make_interval(days => mb_setting_int('strike_s2_days', 14))) where id = p_therapist;
  elsif v_tot >= mb_setting_int('strike_s1_points', 3) and v_prev < mb_setting_int('strike_s1_points', 3) then
    update mb_therapists set suspended_until = greatest(coalesce(suspended_until, now()), now() + make_interval(days => mb_setting_int('strike_s1_days', 3))) where id = p_therapist;
  end if;
  perform mb_notify(p_therapist, '⚠️ Strike from Mira Wellness', '+' || p_points || ': ' || left(p_reason, 150) || ' (now ' || v_tot || ').', 'therapist.html#home');
  return mb_admin_reliability();
end $$;

-- admin settings for travel time and strikes (other settings keep using mb_admin_save_setting)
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
  else raise exception 'Unknown setting.'; end if;
  insert into mb_settings (key, value) values (p_key, v) on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('ok', true);
end $$;

-- 8. Permissions -----------------------------------------------------------------------------
revoke all on function public.mb_setting_num(text, numeric) from public, anon, authenticated;
grant execute on function public.mb_th_free_from(uuid) to anon, authenticated;
grant execute on function public.mb_th_open(uuid) to anon, authenticated;
grant execute on function public.mb_travel_min(timestamptz, text, text) to anon, authenticated;
grant execute on function public.mb_slot_conflict(uuid, timestamptz, timestamptz, text, bigint) to anon, authenticated;
grant execute on function public.mb_setting_num(text, numeric) to anon, authenticated;
grant execute on function public.mb_get_slots(uuid, date, int, text) to anon, authenticated;
grant execute on function public.mb_list_therapists(int, text, text, text) to anon, authenticated;
grant execute on function public.mb_area_counts(int, text) to anon, authenticated;
grant execute on function public.mb_type_summary(text) to anon, authenticated;
grant execute on function public.mb_therapist_status(uuid) to anon, authenticated;
revoke all on function public.mb_bookings_travel_check() from public, anon, authenticated;
revoke all on function public.mb_bookings_strike() from public, anon, authenticated;
revoke all on function public.mb_cancel_penalty(public.mb_bookings) from public, anon, authenticated;
revoke all on function public.mb_strike_points(uuid) from public, anon;
grant execute on function public.mb_strike_points(uuid) to authenticated;
revoke all on function public.mb_cancel_preview(bigint) from public, anon;
grant execute on function public.mb_cancel_preview(bigint) to authenticated;
revoke all on function public.mb_my_reliability() from public, anon;
grant execute on function public.mb_my_reliability() to authenticated;
revoke all on function public.mb_set_offline(timestamptz) from public, anon;
grant execute on function public.mb_set_offline(timestamptz) to authenticated;
revoke all on function public.mb_add_holiday(date, date, text, boolean) from public, anon;
grant execute on function public.mb_add_holiday(date, date, text, boolean) to authenticated;
revoke all on function public.mb_remove_holiday(date, date) from public, anon;
grant execute on function public.mb_remove_holiday(date, date) to authenticated;
revoke all on function public.mb_accept_therapist_rules(text) from public, anon;
grant execute on function public.mb_accept_therapist_rules(text) to authenticated;
revoke all on function public.mb_admin_reliability() from public, anon;
grant execute on function public.mb_admin_reliability() to authenticated;
revoke all on function public.mb_admin_excuse_strike(bigint, text) from public, anon;
grant execute on function public.mb_admin_excuse_strike(bigint, text) to authenticated;
revoke all on function public.mb_admin_lift_suspension(uuid) from public, anon;
grant execute on function public.mb_admin_lift_suspension(uuid) to authenticated;
revoke all on function public.mb_admin_add_strike(uuid, int, text) from public, anon;
grant execute on function public.mb_admin_add_strike(uuid, int, text) to authenticated;
revoke all on function public.mb_admin_save_setting2(text, text) from public, anon;
grant execute on function public.mb_admin_save_setting2(text, text) to authenticated;

select case when exists (select 1 from pg_trigger where tgname = 'mb_bookings_strike')
             and exists (select 1 from pg_trigger where tgname = 'mb_bookings_travel_check')
             and exists (select 1 from pg_proc where proname = 'mb_get_slots' and pronargs = 4) then 1 else 0 end as ok;
