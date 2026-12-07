-- =====================================================================
-- Mira Wellness - travel fee by distance (GPS) v1.35 (2026-12-07)
--
--   * The therapist sets a base location (a GPS pin) once - Services > Service area.
--   * The customer shares GPS when booking. The straight-line km between them gives a travel fee
--     from Admin's price table (default: 0-5 km free, 5-10 km P100, 10-20 km P200, 20-30 km P300,
--     over 30 km: the booking is refused).
--   * The fee is added to the total (GCash / deposit use the total). The therapist keeps 100% of it:
--     commission is only on the massage price.
--   * No GPS from the customer, or no base location from the therapist = no travel fee.
--
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- Needs v1.34 first.
-- =====================================================================

alter table public.mb_therapists add column if not exists base_lat numeric(9,6);
alter table public.mb_therapists add column if not exists base_lng numeric(9,6);
alter table public.mb_bookings   add column if not exists travel_fee numeric(10,2) not null default 0;
alter table public.mb_bookings   add column if not exists travel_km  numeric(6,1)  not null default 0;

insert into public.mb_settings (key, value) values ('travel_on', '1') on conflict (key) do nothing;
insert into public.mb_settings (key, value) values ('travel_tiers', '[[5,0],[10,100],[20,200],[30,300]]') on conflict (key) do nothing;

-- fee for a distance in km (null = too far)
create or replace function public.mb_travel_fee(p_km numeric)
returns numeric language plpgsql stable security definer set search_path = public as $$
declare t jsonb; e jsonb;
begin
  if coalesce((select value from mb_settings where key = 'travel_on'), '1') <> '1' then return 0; end if;
  t := coalesce(nullif((select value from mb_settings where key = 'travel_tiers'), '')::jsonb, '[[5,0],[10,100],[20,200],[30,300]]'::jsonb);
  for e in select value from jsonb_array_elements(t) order by (value->>0)::numeric loop
    if p_km <= (e->>0)::numeric then return (e->>1)::numeric; end if;
  end loop;
  return null;
end $$;

-- the travel part of a booking: {on, has_base, needs_gps, km, fee, too_far}
create or replace function public.mb_travel_calc(p_service bigint, p_lat numeric, p_lng numeric)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare t record; v_km numeric; v_fee numeric;
begin
  if coalesce((select value from mb_settings where key = 'travel_on'), '1') <> '1' then return jsonb_build_object('on', false, 'fee', 0, 'km', 0); end if;
  select th.base_lat, th.base_lng into t from mb_services s join mb_therapists th on th.id = s.therapist_id where s.id = p_service;
  if not found or t.base_lat is null or t.base_lng is null then return jsonb_build_object('on', true, 'has_base', false, 'fee', 0, 'km', 0); end if;
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
    return jsonb_build_object('on', true, 'has_base', true, 'needs_gps', true, 'fee', 0, 'km', 0);
  end if;
  v_km := round(mb_distance_m(t.base_lat, t.base_lng, p_lat, p_lng) / 1000.0, 1);
  v_fee := mb_travel_fee(v_km);
  return jsonb_build_object('on', true, 'has_base', true, 'km', v_km, 'fee', coalesce(v_fee, 0), 'too_far', v_fee is null);
end $$;

-- price preview with travel
create or replace function public.mb_quote_v3(p_service bigint, p_code text default '', p_addons bigint[] default null, p_lat numeric default null, p_lng numeric default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare r jsonb; tc jsonb;
begin
  r := mb_quote_v2(p_service, p_code, p_addons);
  if r is null then return null; end if;
  tc := mb_travel_calc(p_service, p_lat, p_lng);
  return r || jsonb_build_object('price', (r->>'price')::numeric + coalesce((tc->>'fee')::numeric, 0),
      'travel_fee', coalesce((tc->>'fee')::numeric, 0), 'travel_km', coalesce((tc->>'km')::numeric, 0),
      'travel_too_far', coalesce((tc->>'too_far')::boolean, false), 'travel_needs_gps', coalesce((tc->>'needs_gps')::boolean, false));
end $$;

-- the booking trigger (same as v1.27 + travel fee)
create or replace function public.mb_bookings_discount()
returns trigger language plpgsql security definer set search_path = public as $$
declare q jsonb; v_tc jsonb; v_fee numeric := 0; v_lat numeric := nullif(current_setting('mb.cust_lat', true), '')::numeric; v_lng numeric := nullif(current_setting('mb.cust_lng', true), '')::numeric; v_pct int := mb_setting_int('commission_pct', 20); v_comm numeric; v_code text := coalesce(current_setting('mb.promo_code', true), '');
begin
  -- travel fee (only when the customer shared GPS and the therapist set a base location)
  v_tc := mb_travel_calc(new.service_id, v_lat, v_lng);
  if coalesce((v_tc->>'too_far')::boolean, false) then
    raise exception 'This therapist is too far from your location (% km). Please choose a therapist closer to you.', v_tc->>'km';
  end if;
  v_fee := coalesce((v_tc->>'fee')::numeric, 0);
  if v_lat is not null and v_lng is not null then new.cust_lat := round(v_lat, 6); new.cust_lng := round(v_lng, 6); end if;
  new.travel_fee := v_fee; new.travel_km := coalesce((v_tc->>'km')::numeric, 0);
  q := mb_price_calc(new.customer_id, new.service_id, v_code, null);
  if q is null then return new; end if;
  if v_code <> '' and (q->>'code_error') <> '' then raise exception '%', q->>'code_error'; end if;
  new.addons := coalesce(q->'addons', '[]'::jsonb);
  new.addons_total := coalesce((q->>'addons_total')::numeric, 0);
  if (q->>'discount')::numeric <= 0 and new.addons_total <= 0 then
    new.list_price := new.price; new.price := new.price + v_fee; new.therapist_earning := new.price - new.commission; return new;
  end if;
  v_comm := round((q->>'list_price')::numeric * v_pct / 100.0);
  new.list_price := (q->>'list_price')::numeric;
  new.discount := (q->>'discount')::numeric;
  new.discount_therapist := (q->>'discount_therapist')::numeric;
  new.discount_mira := (q->>'discount_mira')::numeric;
  new.price := (q->>'price')::numeric + v_fee;
  -- Mira's share of the discount comes out of the commission (can go below 0: then Mira owes the therapist)
  new.commission := v_comm - new.discount_mira;
  new.therapist_earning := new.price - new.commission;
  new.campaign_id := nullif(q->>'campaign_id','')::bigint;
  new.promo_id := nullif(q->>'promo_id','')::bigint;
  new.voucher_id := nullif(q->>'voucher_id','')::bigint;
  new.discount_label := left(coalesce(q->>'label',''), 120);
  if new.deposit_amount > new.price then new.deposit_amount := new.price; end if;
  return new;
end $$;


-- booking with GPS
create or replace function public.mb_create_booking_v5(p_service bigint, p_start timestamptz, p_address text, p_area text, p_phone text,
                                                       p_notes text default '', p_payment text default 'cash', p_code text default '', p_addons bigint[] default null,
                                                       p_lat numeric default null, p_lng numeric default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r jsonb;
begin
  perform set_config('mb.cust_lat', coalesce(p_lat::text, ''), true);
  perform set_config('mb.cust_lng', coalesce(p_lng::text, ''), true);
  r := mb_create_booking_v4(p_service, p_start, p_address, p_area, p_phone, p_notes, p_payment, p_code, p_addons);
  perform set_config('mb.cust_lat', '', true);
  perform set_config('mb.cust_lng', '', true);
  return r;
end $$;

-- therapist: save / check my base location
create or replace function public.mb_set_my_base(p_lat numeric, p_lng numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from mb_therapists where id = auth.uid()) then raise exception 'Therapists only.'; end if;
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then raise exception 'We could not read your location. Please try again.'; end if;
  update mb_therapists set base_lat = round(p_lat, 6), base_lng = round(p_lng, 6), updated_at = now() where id = auth.uid();
  return jsonb_build_object('set', true);
end $$;

create or replace function public.mb_my_base()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('set', coalesce((select base_lat is not null from mb_therapists where id = auth.uid()), false),
                            'on', coalesce((select value from mb_settings where key = 'travel_on'), '1') = '1');
$$;

-- admin: the price table
create or replace function public.mb_admin_travel()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return jsonb_build_object('on', coalesce((select value from mb_settings where key = 'travel_on'), '1') = '1',
    'tiers', coalesce(nullif((select value from mb_settings where key = 'travel_tiers'), '')::jsonb, '[[5,0],[10,100],[20,200],[30,300]]'::jsonb),
    'with_base', (select count(*) from mb_therapists where base_lat is not null and status = 'approved'),
    'approved', (select count(*) from mb_therapists where status = 'approved'));
end $$;

create or replace function public.mb_admin_travel_save(p_on boolean, p_tiers jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare e jsonb; v_prev numeric := 0; v_n int := 0;
begin
  perform mb_require_admin();
  if jsonb_typeof(p_tiers) <> 'array' or jsonb_array_length(p_tiers) not between 1 and 8 then raise exception 'Please give 1 to 8 distance steps.'; end if;
  for e in select value from jsonb_array_elements(p_tiers) loop
    if jsonb_typeof(e) <> 'array' or jsonb_array_length(e) <> 2 then raise exception 'Each step needs a distance and a fee.'; end if;
    if (e->>0)::numeric <= v_prev or (e->>0)::numeric > 200 then raise exception 'Distances must go up (km), up to 200.'; end if;
    if (e->>1)::numeric < 0 or (e->>1)::numeric > 5000 then raise exception 'A fee must be between P0 and P5,000.'; end if;
    v_prev := (e->>0)::numeric; v_n := v_n + 1;
  end loop;
  insert into mb_settings (key, value) values ('travel_on', case when coalesce(p_on, true) then '1' else '0' end)
    on conflict (key) do update set value = excluded.value;
  insert into mb_settings (key, value) values ('travel_tiers', p_tiers::text) on conflict (key) do update set value = excluded.value;
  return mb_admin_travel();
end $$;

-- the booking JSON (same as v1.28 + travel fee)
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
    'addons', b.addons, 'addons_total', b.addons_total, 'travel_fee', b.travel_fee, 'travel_km', b.travel_km,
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

revoke all on function public.mb_travel_fee(numeric) from public, anon, authenticated;
revoke all on function public.mb_travel_calc(bigint, numeric, numeric) from public, anon, authenticated;
revoke all on function public.mb_bookings_discount() from public, anon, authenticated;
revoke all on function public.mb_quote_v3(bigint, text, bigint[], numeric, numeric) from public;
grant execute on function public.mb_quote_v3(bigint, text, bigint[], numeric, numeric) to anon, authenticated;   -- visitors see the price before logging in
revoke all on function public.mb_create_booking_v5(bigint, timestamptz, text, text, text, text, text, text, bigint[], numeric, numeric) from public, anon;
grant execute on function public.mb_create_booking_v5(bigint, timestamptz, text, text, text, text, text, text, bigint[], numeric, numeric) to authenticated;
revoke all on function public.mb_set_my_base(numeric, numeric) from public, anon;
grant execute on function public.mb_set_my_base(numeric, numeric) to authenticated;
revoke all on function public.mb_my_base() from public, anon;
grant execute on function public.mb_my_base() to authenticated;
revoke all on function public.mb_admin_travel() from public, anon;
grant execute on function public.mb_admin_travel() to authenticated;
revoke all on function public.mb_admin_travel_save(boolean, jsonb) from public, anon;
grant execute on function public.mb_admin_travel_save(boolean, jsonb) to authenticated;

-- Check (should show ok = 1)
select case when exists (select 1 from pg_proc where proname = 'mb_create_booking_v5')
             and exists (select 1 from pg_proc where proname = 'mb_quote_v3')
             and exists (select 1 from information_schema.columns where table_name = 'mb_bookings' and column_name = 'travel_fee')
             and exists (select 1 from information_schema.columns where table_name = 'mb_therapists' and column_name = 'base_lat')
  then 1 else 0 end as ok;
