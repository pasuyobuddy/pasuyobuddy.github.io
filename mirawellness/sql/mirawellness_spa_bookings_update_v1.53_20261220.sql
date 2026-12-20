-- Mira Wellness v1.53: Spa Partner, stage 2 (customers book a spa, the spa assigns a therapist).
-- Needs v1.52. It does not touch your ON/OFF switch. While the switch is OFF, nothing changes for customers and therapists.
-- The spa's money is only written down on each booking here. The spa wallet comes in stage 3. Safe to run more than once.

-- 1. Tables and columns
alter table public.mb_spas add column if not exists photo_url text not null default '';
alter table public.mb_spas add column if not exists bio text not null default '';
alter table public.mb_spas add column if not exists areas text[] not null default '{}';

create table if not exists public.mb_spa_services (
  id           bigserial primary key,
  spa_id       uuid not null references public.mb_spas(id) on delete cascade,
  type_id      int not null references public.mb_massage_types(id),
  duration_min int not null check (duration_min in (60, 90, 120)),
  price        numeric(10,2) not null check (price between 100 and 50000),
  unique (spa_id, type_id, duration_min)
);
alter table public.mb_spa_services enable row level security;
revoke all on public.mb_spa_services from public, anon, authenticated;

-- a request to a spa: the price is fixed when the customer sends it
alter table public.mb_requests add column if not exists spa_id uuid references public.mb_spas(id) on delete cascade;
alter table public.mb_requests add column if not exists spa_price numeric(10,2) not null default 0;
alter table public.mb_requests add column if not exists spa_sur numeric(10,2) not null default 0;
alter table public.mb_requests add column if not exists spa_sur_label text not null default '';
alter table public.mb_requests add column if not exists spa_note text not null default '';
create index if not exists mb_requests_spa on public.mb_requests (spa_id) where spa_id is not null;

-- a spa booking: therapist_earning = what the spa gets (price - commission), spa_fee = what the spa pays its therapist
alter table public.mb_bookings add column if not exists spa_id uuid references public.mb_spas(id);
alter table public.mb_bookings add column if not exists spa_fee numeric(10,2) not null default 0;
alter table public.mb_bookings add column if not exists spa_alert text not null default '';
alter table public.mb_bookings add column if not exists spa_changed_at timestamptz;
create index if not exists mb_bookings_spa on public.mb_bookings (spa_id, start_at) where spa_id is not null;

-- 2. Small helpers
-- an active member of an approved spa gets bookings only from the spa (one team at a time, no double bookings)
create or replace function public.mb_in_spa(p_therapist uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select mb_spa_on() and exists (select 1 from mb_spa_members m join mb_spas s on s.id = m.spa_id and s.status = 'approved'
                                 where m.therapist_id = p_therapist and m.status = 'active');
$$;

-- can customers book this spa now? online payment is required (no cash for spas)
create or replace function public.mb_spa_open(p_spa uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select (mb_spa_on() or mb_is_admin())
     and coalesce((select value from mb_settings where key = 'online_payments'), '') in ('test','live')
     and exists (select 1 from mb_spas where id = p_spa and status = 'approved')
     and exists (select 1 from mb_spa_services where spa_id = p_spa)
     and exists (select 1 from mb_spa_members m join mb_therapists t on t.id = m.therapist_id and t.status = 'approved' where m.spa_id = p_spa and m.status = 'active');
$$;

create or replace function public.mb_spa_fee(p_spa uuid, p_therapist uuid, p_price numeric)
returns numeric language sql stable security definer set search_path = public as $$
  select case when fee_type = 'percent' then round(p_price * fee_value / 100) else coalesce(fee_value, 0) end
  from mb_spa_members where spa_id = p_spa and therapist_id = p_therapist;
$$;

-- why a team member cannot take this time ('' = free)
create or replace function public.mb_spa_why(p_spa uuid, p_therapist uuid, p_customer uuid, p_start timestamptz, p_end timestamptz, p_area text, p_gender text, p_skip bigint)
returns text language plpgsql stable security definer set search_path = public as $$
declare t mb_therapists; v_st text;
begin
  select status into v_st from mb_spa_members where spa_id = p_spa and therapist_id = p_therapist;
  select * into t from mb_therapists where id = p_therapist;
  return case
    when v_st is null then 'Not in your team'
    when v_st <> 'active' then 'Not active in your team'
    when t.status <> 'approved' then 'Not approved by Mira Wellness yet'
    when t.id = p_customer then 'This is the customer'
    when coalesce(p_gender, '') <> '' and t.gender <> p_gender then 'Customer asked for a ' || p_gender || ' therapist'
    when mb_th_free_from(t.id) > p_start then 'Offline or suspended at that time'
    when exists (select 1 from mb_blocked_dates where therapist_id = t.id and day = (p_start at time zone 'Asia/Manila')::date) then 'Day off'
    when mb_slot_conflict(t.id, p_start, p_end, p_area, p_skip) then 'Has another booking near that time'
    else '' end;
end $$;

-- extra fields of a spa booking. The therapist sees only their own fee, the spa never sees the customer's phone number.
create or replace function public.mb_spa_json(b mb_bookings, p_as text)
returns jsonb language sql stable security definer set search_path = public as $$
  select case when b.spa_id is null then '{}'::jsonb else
    jsonb_build_object('spa', (select jsonb_build_object('id', s.id, 'name', s.name) from mb_spas s where s.id = b.spa_id), 'spa_changed', b.spa_changed_at is not null)
    || case p_as
      when 'therapist' then jsonb_build_object('price', b.spa_fee, 'list_price', b.spa_fee, 'therapist_earning', b.spa_fee, 'commission', 0, 'time_surcharge', 0,
                              'therapist_fee_share', 0, 'cancel_fee', 0, 'refund_amount', 0, 'job_refused', b.spa_alert <> '')
      when 'customer' then jsonb_build_object('therapist_earning', null, 'commission', null, 'therapist_fee_share', null)
      when 'spa' then jsonb_build_object('spa_fee', b.spa_fee, 'spa_alert', b.spa_alert,
                              'customer', (select jsonb_build_object('id', null, 'name', c.full_name, 'phone', null) from mb_profiles c where c.id = b.customer_id))
      else jsonb_build_object('spa_fee', b.spa_fee, 'spa_alert', b.spa_alert) end end;
$$;

-- 3. Existing functions, with small changes for spa bookings. Individual bookings work exactly as before.
-- free times of one therapist, also used for spas

create or replace function public.mb_slots_raw(p_therapist uuid, p_date date, p_duration integer, p_area text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
end $function$;


create or replace function public.mb_get_slots(p_therapist uuid, p_date date, p_duration integer, p_area text default null::text)
returns jsonb language sql stable security definer set search_path = public as $$
  select case when mb_in_spa(p_therapist) then '[]'::jsonb else mb_slots_raw(p_therapist, p_date, p_duration, p_area) end;
$$;


create or replace function public.mb_th_open(p_therapist uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(mb_th_free_from(p_therapist) <= now(), true) and not mb_in_spa(p_therapist);
$function$;

create or replace function public.mb_any_slots(p_type integer, p_duration integer, p_date date, p_area text, p_gender text DEFAULT ''::text, p_budget numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with th as (
    select t.id, s.price from mb_therapists t join mb_services s on s.therapist_id = t.id and s.active and s.type_id = p_type and s.duration_min = p_duration
    where t.status = 'approved' and not mb_in_spa(t.id) and t.id is distinct from auth.uid() and (t.area = p_area or p_area = any(t.service_areas))
      and (coalesce(p_gender,'') = '' or t.gender = p_gender) and (p_budget is null or s.price <= p_budget)
  ), sl as (select jsonb_array_elements_text(mb_get_slots(th.id, p_date, p_duration, p_area)) as s, th.id from th)
  select jsonb_build_object(
    'slots', coalesce((select jsonb_agg(x.s order by x.s) from (select s, count(distinct id) n from sl group by s) x), '[]'),
    'counts', coalesce((select jsonb_object_agg(x.s, x.n) from (select s, count(distinct id) n from sl group by s) x), '{}'),
    'therapists', (select count(*) from th), 'min_price', (select min(price) from th), 'max_price', (select max(price) from th));
$function$;

create or replace function public.mb_therapists_near(p_lat numeric, p_lng numeric, p_type integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r jsonb;
begin
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then return '[]'::jsonb; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'display_name', x.display_name, 'photo_url', x.photo_url, 'area', x.area,
           'rating_avg', x.rating_avg, 'rating_count', x.rating_count, 'km', x.km, 'fee', x.fee) order by x.km, x.rating_avg desc nulls last, x.display_name), '[]'::jsonb)
    into r
  from (
    select th.id, th.display_name, th.photo_url, th.area, th.rating_avg, th.rating_count,
           ceil(mb_distance_m(th.base_lat, th.base_lng, p_lat, p_lng) / 1000.0)::int as km,
           mb_travel_fee(round(mb_distance_m(th.base_lat, th.base_lng, p_lat, p_lng) / 1000.0, 1)) as fee
    from mb_therapists th
    where th.status = 'approved' and not mb_in_spa(th.id) and th.base_lat is not null and th.base_lng is not null
      and exists (select 1 from mb_services s join mb_massage_types mt on mt.id = s.type_id and mt.active
                  where s.therapist_id = th.id and s.active and (p_type is null or s.type_id = p_type))
  ) x
  where x.fee is not null;   -- null fee = too far
  return r;
end $function$;

create or replace function public.mb_area_counts(p_type integer DEFAULT NULL::integer, p_gender text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with th as (
    select t.id, t.area, t.service_areas from mb_therapists t
    where t.status = 'approved' and not mb_in_spa(t.id) and t.id is distinct from auth.uid()
      and (p_gender is null or p_gender = '' or t.gender = p_gender)
      and exists (select 1 from mb_services s join mb_massage_types mt on mt.id = s.type_id and mt.active
                  where s.therapist_id = t.id and s.active and (p_type is null or s.type_id = p_type))
  ), a as (
    select id, area as city from th where area <> ''
    union
    select id, unnest(service_areas) from th
    union
    select s.id, unnest(s.areas) from mb_spas s where mb_spa_open(s.id)
      and (p_type is null or exists (select 1 from mb_spa_services x where x.spa_id = s.id and x.type_id = p_type))
  )
  select jsonb_build_object(
    'total', (select count(distinct id) from a),
    'areas', coalesce((select jsonb_agg(jsonb_build_object('area', city, 'n', n) order by city)
                       from (select city, count(distinct id) as n from a group by city) z), '[]'));
$function$;

create or replace function public.mb_type_summary(p_area text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', mt.id, 'name', mt.name, 'description', mt.description, 'image_url', mt.image_url,
      'min_price', x.min_price, 'min_duration', x.min_dur, 'therapists', x.n, 'rating', x.rating)
    order by mt.sort, mt.name), '[]')
  from mb_massage_types mt
  join lateral (
    select min(s.price) as min_price,
           (array_agg(s.duration_min order by s.price, s.duration_min))[1] as min_dur,
           count(distinct s.id) as n,
           round(avg(s.rating_avg) filter (where s.rating_count > 0)::numeric, 1) as rating
    from (
      select sv.price, sv.duration_min, t.id, t.rating_avg, t.rating_count
      from mb_services sv join mb_therapists t on t.id = sv.therapist_id and t.status = 'approved' and mb_th_open(t.id)
      where sv.type_id = mt.id and sv.active and (p_area is null or p_area = '' or t.area = p_area or p_area = any(t.service_areas))
      union all
      select x.price, x.duration_min, sp.id, 0, 0
      from mb_spa_services x join mb_spas sp on sp.id = x.spa_id and mb_spa_open(sp.id)
      where x.type_id = mt.id and (p_area is null or p_area = '' or p_area = any(sp.areas))
    ) s
  ) x on true
  where mt.active and x.n > 0;
$function$;

create or replace function public.mb_req_service(r mb_requests, p_therapist uuid)
 RETURNS bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select s.id from mb_services s join mb_therapists th on th.id = s.therapist_id
  where r.spa_id is null and s.therapist_id = p_therapist and s.active and s.type_id = r.type_id and s.duration_min = r.duration_min
    and th.status = 'approved' and th.id <> r.customer_id and th.id is distinct from r.exclude_therapist
    and (r.gender = '' or th.gender = r.gender)
    and (th.area = r.area or r.area = any(th.service_areas))
    and (r.budget is null or s.price <= r.budget)
    and mb_get_slots(th.id, (r.start_at at time zone 'Asia/Manila')::date, r.duration_min, r.area)
        @> to_jsonb(array[to_char(r.start_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')])
  order by s.price limit 1;
$function$;

create or replace function public.mb_req_json(r mb_requests)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object('id', r.id, 'type_name', r.type_name, 'duration_min', r.duration_min, 'start_at', r.start_at, 'area', r.area,
    'budget', r.budget, 'gender', r.gender, 'payment_method', r.payment_method, 'status', case when r.status = 'open' and r.expires_at < now() then 'expired' else r.status end,
    'expires_at', r.expires_at, 'created_at', r.created_at, 'carry_amount', r.carry_amount, 'booking_id', r.booking_id, 'from_booking', r.from_booking)
    || case when r.spa_id is null then '{}'::jsonb else jsonb_build_object('spa', (select jsonb_build_object('id', s.id, 'name', s.name) from mb_spas s where s.id = r.spa_id),
         'price', r.spa_price + r.spa_sur, 'spa_note', r.spa_note) end;
$function$;

create or replace function public.mb_booking_json(b mb_bookings, p_as text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
    'addons', b.addons, 'addons_total', b.addons_total, 'travel_fee', b.travel_fee, 'travel_km', b.travel_km, 'time_surcharge', b.time_surcharge, 'time_surcharge_label', b.time_surcharge_label,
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
                 from mb_profiles c where c.id = b.customer_id)) || mb_spa_json(b, p_as);
$function$;

create or replace function public.mb_bookings_wallet_after()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_net numeric; v_free numeric; w mb_wallets;
begin
  if new.spa_id is not null then return null; end if;   -- spa booking: the money is the spa's, never the therapist's wallet
  if new.status = 'completed' and old.status is distinct from 'completed' then
    if new.payment_method = 'cash' then
      v_net := mb_booking_net_commission(new);
      if v_net > 0 then
        insert into mb_wallets (therapist_id) values (new.therapist_id) on conflict (therapist_id) do nothing;
        perform mb_wallet_expire(new.therapist_id);
        select * into w from mb_wallets where therapist_id = new.therapist_id for update;
        v_free := least(greatest(w.free, 0), v_net);   -- free credit pays first
        perform mb_wallet_move(new.therapist_id, 'commission', -(v_net - v_free), -v_free, new.id, null,
          'Cash booking · ' || new.type_name || ' #' || new.id);
      elsif v_net < 0 then
        -- the deposit Massage Buddy holds is bigger than the commission: the rest is the therapist's
        perform mb_wallet_move(new.therapist_id, 'earning', -v_net, 0, new.id, null, 'Deposit share · ' || new.type_name || ' #' || new.id);
      end if;
    elsif new.payment_method = 'gcash' and new.payment_status = 'paid' then
      perform mb_wallet_move(new.therapist_id, 'earning', new.therapist_earning, 0, new.id, null,
        'GCash booking · ' || new.type_name || ' #' || new.id);
      perform mb_notify(new.therapist_id, 'Earning added to your wallet 💰',
        '₱' || to_char(new.therapist_earning, 'FM999,999.00') || ' from your ' || new.type_name || ' GCash booking.', 'therapist.html#earnings');
    end if;
  end if;
  if coalesce(new.therapist_fee_share, 0) > 0 and coalesce(old.therapist_fee_share, 0) = 0 then
    perform mb_wallet_move(new.therapist_id, 'fee_share', new.therapist_fee_share, 0, new.id, null,
      'Cancellation fee share · #' || new.id);
  end if;
  return null;
end $function$;

create or replace function public.mb_therapist_money(p_therapist uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with x as (
    select
      (select coalesce(sum(commission - case when paid_at is not null then deposit_amount else 0 end),0)
         from mb_bookings where therapist_id = p_therapist and spa_id is null and status = 'completed' and payment_method = 'cash') as cash_comm,
      (select coalesce(sum(therapist_earning),0) from mb_bookings where therapist_id = p_therapist and spa_id is null and status = 'completed' and payment_method = 'gcash' and payment_status = 'paid') as online_owed,
      (select coalesce(sum(therapist_fee_share),0) from mb_bookings where therapist_id = p_therapist and spa_id is null and therapist_fee_share > 0) as fee_owed,
      (select coalesce(sum(amount),0) from mb_settlements where therapist_id = p_therapist and direction = 'to_platform') as paid_in,
      (select coalesce(sum(amount),0) from mb_settlements where therapist_id = p_therapist and direction = 'to_therapist') as paid_out)
  select jsonb_build_object('cash_commission_due', cash_comm, 'online_earnings_owed', online_owed, 'fee_share_owed', fee_owed,
    'paid_to_platform', paid_in, 'paid_to_therapist', paid_out,
    'balance', cash_comm - online_owed - fee_owed - paid_in + paid_out) from x;
$function$;

create or replace function public.mb_my_earnings()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_uid uuid := mb_require_therapist();
  v_today date := (now() at time zone 'Asia/Manila')::date;
  m jsonb := mb_therapist_money(v_uid);
begin
  return jsonb_build_object(
    'today', (select jsonb_build_object('count', count(*), 'gross', coalesce(sum(case when spa_id is null then price else spa_fee end),0), 'net', coalesce(sum(case when spa_id is null then therapist_earning else spa_fee end),0))
              from mb_bookings where therapist_id = v_uid and status = 'completed' and (start_at at time zone 'Asia/Manila')::date = v_today),
    'week',  (select jsonb_build_object('count', count(*), 'gross', coalesce(sum(case when spa_id is null then price else spa_fee end),0), 'net', coalesce(sum(case when spa_id is null then therapist_earning else spa_fee end),0))
              from mb_bookings where therapist_id = v_uid and status = 'completed' and (start_at at time zone 'Asia/Manila')::date > v_today - 7),
    'month', (select jsonb_build_object('count', count(*), 'gross', coalesce(sum(case when spa_id is null then price else spa_fee end),0), 'net', coalesce(sum(case when spa_id is null then therapist_earning else spa_fee end),0))
              from mb_bookings where therapist_id = v_uid and status = 'completed' and (start_at at time zone 'Asia/Manila')::date > v_today - 30),
    -- kept for older app versions
    'commission_due', (m->>'cash_commission_due')::numeric, 'commission_paid', (m->>'paid_to_platform')::numeric,
    'money', m, 'balance', (m->>'balance')::numeric,
    'commission_pct', mb_setting_int('commission_pct', 20),
    'settlements', (select coalesce(jsonb_agg(jsonb_build_object('amount', amount, 'reference', reference, 'note', note,
                      'direction', direction, 'created_at', created_at) order by created_at desc), '[]')
                    from (select * from mb_settlements where therapist_id = v_uid order by created_at desc limit 30) s));
end $function$;

create or replace function public.mb_cancel_booking(p_booking bigint, p_reason text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
  if b.spa_id is not null and v_who = 'therapist' then raise exception 'This job is from your spa. Please tap "I can''t do this job" so your spa can send another therapist.'; end if;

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
  if v_who = 'customer' and b.spa_changed_at is not null and b.status = 'confirmed' then v_pct := 100; end if;   -- the spa changed the therapist: free to cancel
  perform mb_queue_refund(b.id, v_pct, 'Cancelled by ' || v_who, v_who = 'customer' and v_pct < 100);

  if v_who <> 'customer' then
    perform mb_notify(b.customer_id, 'Booking cancelled',
      'Your ' || b.type_name || ' on ' || mb_when(b.start_at) || ' was cancelled' ||
      case when coalesce(p_reason,'') <> '' then ': ' || p_reason else '.' end, 'index.html#bookings');
  end if;
  if v_who <> 'therapist' then
    perform mb_notify(b.therapist_id, 'Booking cancelled',
      'The ' || b.type_name || ' on ' || mb_when(b.start_at) || ' was cancelled by the ' || v_who || '.' ||
      case when v_who = 'customer' and v_pct < 100 and b.paid_at is not null and b.spa_id is null
           then ' You get ₱' || to_char(round(least(case when b.payment_method = 'gcash' then b.price else b.deposit_amount end,
                                                   b.price * (100 - v_pct) / 100.0) * mb_setting_int('fee_therapist_share_pct', 80) / 100.0, 2), 'FM999,999.00') || ' from the cancellation fee.' else '' end,
      'therapist.html#bookings');
  end if;
  return jsonb_build_object('ok', true, 'refund_pct', case when b.paid_at is not null then v_pct else null end);
end $function$;

create or replace function public.mb_run_jobs_b()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r record; n int := 0;
begin
  for r in select * from mb_requests where status = 'open' and expires_at < now() for update skip locked loop
    update mb_requests set status = 'expired' where id = r.id;
    if r.carry_amount > 0 then perform mb_release_held(r.from_booking); end if;
    if r.spa_id is not null then
      perform mb_notify(r.customer_id, 'The spa did not answer', coalesce((select name from mb_spas where id = r.spa_id), 'The spa') || ' did not answer in time for your ' || r.type_name || ' on ' || mb_when(r.start_at) || '. You paid nothing. Please try another spa, therapist or time.', 'index.html#bookings');
      perform mb_notify(r.spa_id, 'You missed a booking request', r.type_name || ' on ' || mb_when(r.start_at) || ' expired because nobody answered.', 'spa.html#bookings');
      n := n + 1; continue;
    end if;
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
end $function$;

create or replace function public.mb_admin_spas()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform mb_require_admin();
  return jsonb_build_object('on', mb_spa_on(), 'spas', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'name', s.name, 'owner_name', s.owner_name,
      'phone', s.phone, 'email', p.email, 'address', s.address, 'area', s.area, 'docs', s.docs, 'status', s.status, 'admin_note', s.admin_note,
      'code', s.code, 'jobs', (select count(*) from mb_bookings b where b.spa_id = s.id and b.status = 'completed'),
      'earned', (select coalesce(sum(case when b.status = 'completed' and b.payment_status = 'paid' then b.therapist_earning else 0 end + b.therapist_fee_share), 0) from mb_bookings b where b.spa_id = s.id),
      'agreed_at', s.agreed_at, 'created_at', s.created_at,
      'team', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.display_name, 'status', m.status, 'mira_status', t.status) order by t.display_name), '[]')
               from mb_spa_members m join mb_therapists t on t.id = m.therapist_id where m.spa_id = s.id))
      order by case s.status when 'pending' then 0 when 'approved' then 1 else 2 end, s.created_at desc), '[]')
    from mb_spas s join mb_profiles p on p.id = s.id));
end $function$;

-- 4. Spa owner: prices, cities, photo
create or replace function public.mb_spa_menu()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner();
begin
  return (select jsonb_build_object('photo_url', s.photo_url, 'bio', s.bio, 'areas', to_jsonb(s.areas), 'area', s.area, 'open', mb_spa_open(s.id),
      'online', coalesce((select value from mb_settings where key = 'online_payments'), '') in ('test','live'),
      'commission_pct', mb_setting_int('commission_pct', 20),
      'types', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name) order by t.sort, t.name), '[]') from mb_massage_types t where t.active),
      'services', (select coalesce(jsonb_agg(jsonb_build_object('type_id', x.type_id, 'duration_min', x.duration_min, 'price', x.price)), '[]') from mb_spa_services x where x.spa_id = s.id))
    from mb_spas s where s.id = v_uid);
end $$;

create or replace function public.mb_spa_save_menu(p_photo text, p_bio text, p_areas text[], p_services jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner(); e jsonb; v_areas text[]; v_photo text := trim(coalesce(p_photo, ''));
begin
  select coalesce(array_agg(distinct c.name), '{}') into v_areas from mb_cities c where c.name = any(coalesce(p_areas, '{}'));
  if cardinality(v_areas) = 0 then raise exception 'Please choose at least one city.'; end if;
  if v_photo <> '' and v_photo is distinct from (select photo_url from mb_spas where id = v_uid)
     and v_photo !~ ('^https?://[^/]+/storage/v1/object/public/mb-photos/' || v_uid || '/[^ ]+$') then raise exception 'Invalid photo.'; end if;
  if jsonb_typeof(coalesce(p_services, '[]')) <> 'array' or jsonb_array_length(coalesce(p_services, '[]')) > 200 then raise exception 'Please check your prices.'; end if;
  for e in select value from jsonb_array_elements(coalesce(p_services, '[]')) loop
    if (e->>'duration_min')::int not in (60, 90, 120) then raise exception 'Duration must be 60, 90 or 120 minutes.'; end if;
    if coalesce((e->>'price')::numeric, 0) not between 100 and 50000 then raise exception 'Price must be between ₱100 and ₱50,000.'; end if;
    if not exists (select 1 from mb_massage_types where id = (e->>'type_id')::int and active) then raise exception 'Unknown massage type.'; end if;
  end loop;
  update mb_spas set photo_url = v_photo, bio = left(trim(coalesce(p_bio, '')), 400), areas = v_areas, updated_at = now() where id = v_uid;
  delete from mb_spa_services where spa_id = v_uid;
  insert into mb_spa_services (spa_id, type_id, duration_min, price)
    select distinct on (1, 2, 3) v_uid, (x->>'type_id')::int, (x->>'duration_min')::int, round((x->>'price')::numeric) from jsonb_array_elements(coalesce(p_services, '[]')) x;
  return mb_spa_menu();
end $$;

-- 5. Customer: see spas, free times, send a request. No payment until the spa assigns a therapist.
create or replace function public.mb_spa_card(p_spa uuid, p_type integer)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', s.id, 'name', s.name, 'photo_url', s.photo_url, 'bio', s.bio, 'area', s.area, 'areas', to_jsonb(s.areas),
    'min_price', (select min(price) from mb_spa_services where spa_id = s.id and (p_type is null or type_id = p_type)),
    'team', (select count(*) from mb_spa_members m join mb_therapists t on t.id = m.therapist_id and t.status = 'approved' where m.spa_id = s.id and m.status = 'active'),
    'rating_count', r.n, 'rating_avg', r.a)
  from mb_spas s cross join lateral (select count(*) n, round(avg(v.stars)::numeric, 1) a from mb_reviews v join mb_bookings b on b.id = v.booking_id where b.spa_id = s.id and not v.hidden) r
  where s.id = p_spa;
$$;

create or replace function public.mb_spa_list(p_type integer default null, p_area text default null)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(mb_spa_card(s.id, p_type) order by s.name), '[]') from mb_spas s
  where s.status = 'approved' and mb_spa_open(s.id) and s.id is distinct from auth.uid()
    and (coalesce(p_area, '') = '' or p_area = any(s.areas))
    and exists (select 1 from mb_spa_services x join mb_massage_types t on t.id = x.type_id and t.active where x.spa_id = s.id and (p_type is null or x.type_id = p_type));
$$;

create or replace function public.mb_spa_get(p_spa uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select case when mb_spa_open(p_spa) then mb_spa_card(p_spa, null) || jsonb_build_object('services',
    (select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'type_id', x.type_id, 'type_name', t.name, 'duration_min', x.duration_min, 'price', x.price) order by t.sort, t.name, x.duration_min), '[]')
     from mb_spa_services x join mb_massage_types t on t.id = x.type_id and t.active where x.spa_id = p_spa)) end;
$$;

create or replace function public.mb_spa_slots(p_spa uuid, p_duration integer, p_date date, p_area text, p_gender text default '')
returns jsonb language sql stable security definer set search_path = public as $$
  with th as (
    select t.id from mb_spa_members m join mb_therapists t on t.id = m.therapist_id and t.status = 'approved'
    where m.spa_id = p_spa and m.status = 'active' and mb_spa_open(p_spa) and t.id is distinct from auth.uid()
      and (coalesce(p_gender, '') = '' or t.gender = p_gender) and p_area = any((select areas from mb_spas where id = p_spa)::text[])
  ), sl as (select jsonb_array_elements_text(mb_slots_raw(th.id, p_date, p_duration, p_area)) as s from th)
  select coalesce(jsonb_agg(jsonb_build_object('t', x.s, 'n', x.n, 'extra', (mb_surcharge_calc(x.s::timestamptz)->>'amount')::numeric, 'extra_label', mb_surcharge_calc(x.s::timestamptz)->>'label') order by x.s), '[]')
  from (select s, count(*) n from sl group by s) x;
$$;

create or replace function public.mb_spa_book(p_service bigint, p_start timestamptz, p_address text, p_area text, p_phone text, p_notes text default '', p_gender text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile(); x mb_spa_services; r mb_requests; me mb_profiles; v_type text; v_sur jsonb; v_phone text := trim(coalesce(p_phone, '')); v_end timestamptz;
begin
  select * into me from mb_profiles where id = v_uid;
  if me.blocked then raise exception 'Your account cannot make bookings. Please contact support.'; end if;
  if me.terms_accepted_at is null then raise exception 'Please accept the Terms & Conditions, Privacy Policy and Refund Policy before booking.'; end if;
  if mb_unpaid_rules_on() and me.unpaid_pause_until > now() then raise exception 'New bookings are paused until %. Please try again then.', mb_pause_when(me.unpaid_pause_until); end if;
  if coalesce(me.owed_amount, 0) > 0 then raise exception 'You have an unpaid no-show fee (₱%). Please contact support to settle it, then you can book again.', me.owed_amount::int; end if;
  if length(trim(coalesce(p_address, ''))) < 8 then raise exception 'Please enter your full address.'; end if;
  if mb_is_verified(v_uid) then v_phone := me.phone; end if;
  if length(regexp_replace(v_phone, '\D', '', 'g')) < 10 then raise exception 'Please enter a valid mobile number.'; end if;
  if coalesce(p_gender, '') not in ('', 'female', 'male') then raise exception 'Please check your booking details.'; end if;
  select s.* into x from mb_spa_services s where s.id = p_service;
  if not found or not mb_spa_open(x.spa_id) then raise exception 'This spa cannot take bookings right now.'; end if;
  if x.spa_id = v_uid then raise exception 'You cannot book your own spa.'; end if;
  select name into v_type from mb_massage_types where id = x.type_id and active;
  if v_type is null then raise exception 'This massage is not available.'; end if;
  if not exists (select 1 from jsonb_array_elements(mb_spa_slots(x.spa_id, x.duration_min, (p_start at time zone 'Asia/Manila')::date, p_area, p_gender)) e where (e->>'t')::timestamptz = p_start) then
    raise exception 'Sorry, this time was just taken. Please choose another time.'; end if;
  perform pg_advisory_xact_lock(hashtext('mb_spa_book_' || v_uid::text));
  v_end := p_start + make_interval(mins => x.duration_min);
  if exists (select 1 from mb_bookings b where b.customer_id = v_uid and mb_booking_active(b.status, b.created_at) and b.start_at < v_end and b.end_at > p_start)
     or exists (select 1 from mb_requests q where q.customer_id = v_uid and q.spa_id is not null and q.status = 'open' and q.expires_at > now()
                and q.start_at < v_end and q.start_at + make_interval(mins => q.duration_min) > p_start) then raise exception 'You already have a booking at this time.'; end if;
  if (select count(*) from mb_requests where customer_id = v_uid and status = 'open' and expires_at > now()) >= 3 then raise exception 'You already have open requests. Please wait for an answer.'; end if;
  v_sur := mb_surcharge_calc(p_start);
  insert into mb_requests (customer_id, type_id, type_name, duration_min, start_at, area, address, contact_phone, notes, payment_method, gender, spa_id, spa_price, spa_sur, spa_sur_label, expires_at)
  values (v_uid, x.type_id, v_type, x.duration_min, p_start, p_area, left(trim(p_address), 300), left(v_phone, 20), left(coalesce(p_notes, ''), 500), 'gcash', coalesce(p_gender, ''),
          x.spa_id, x.price, (v_sur->>'amount')::numeric, left(v_sur->>'label', 120), least(now() + make_interval(mins => mb_setting_int('open_request_min', 30)), p_start - interval '30 minutes'))
  returning * into r;
  perform mb_notify(x.spa_id, '🔔 New booking request', v_type || ' ' || x.duration_min || ' min · ' || p_area || ' · ' || mb_when(p_start) || '. Choose a therapist within ' ||
    mb_setting_int('open_request_min', 30) || ' minutes.', 'spa.html#bookings');
  return mb_req_json(r);
end $$;

-- the customer cancelled the request: tell the spa
create or replace function public.mb_requests_spa_notify()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.spa_id is not null and old.status = 'open' and new.status = 'cancelled' then
    perform mb_notify(new.spa_id, 'Request cancelled', 'The customer cancelled the request for ' || new.type_name || ' on ' || mb_when(new.start_at) || '.', 'spa.html#bookings');
  end if;
  return null;
end $$;
drop trigger if exists mb_requests_spa_notify on public.mb_requests;
create trigger mb_requests_spa_notify after update of status on public.mb_requests for each row execute function public.mb_requests_spa_notify();

-- 6. Spa owner: requests and bookings
create or replace function public.mb_spa_bookings()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner(); v_pct int := mb_setting_int('commission_pct', 20);
begin
  return jsonb_build_object(
    'requests', (select coalesce(jsonb_agg(mb_req_json(r) || jsonb_build_object('customer_name', (select full_name from mb_profiles where id = r.customer_id),
        'address', r.address, 'notes', r.notes, 'list_price', r.spa_price, 'time_surcharge', r.spa_sur, 'time_surcharge_label', r.spa_sur_label,
        'commission', round(r.spa_price * v_pct / 100.0)) order by r.expires_at), '[]')
      from mb_requests r where r.spa_id = v_uid and r.status = 'open' and r.expires_at > now()),
    'bookings', (select coalesce(jsonb_agg(mb_hide_off_booking(mb_booking_json(b, 'spa')) order by b.start_at desc), '[]')
      from mb_bookings b where b.spa_id = v_uid and b.start_at > now() - interval '120 days'));
end $$;

-- team list for one request or booking, with the reason when somebody is not free
create or replace function public.mb_spa_choices(p_request bigint, p_booking bigint default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner(); r mb_requests; b mb_bookings; v_price numeric; v_start timestamptz; v_end timestamptz; v_area text; v_gender text; v_cust uuid;
begin
  if p_booking is not null then
    select * into b from mb_bookings where id = p_booking and spa_id = v_uid;
    if not found then raise exception 'Booking not found.'; end if;
    v_price := b.list_price; v_start := b.start_at; v_end := b.end_at; v_area := b.area; v_cust := b.customer_id;
    v_gender := coalesce((select gender from mb_requests where booking_id = b.id), '');
  else
    select * into r from mb_requests where id = p_request and spa_id = v_uid;
    if not found then raise exception 'This request was not found.'; end if;
    v_price := r.spa_price; v_start := r.start_at; v_end := r.start_at + make_interval(mins => r.duration_min); v_area := r.area; v_cust := r.customer_id; v_gender := r.gender;
  end if;
  return (select coalesce(jsonb_agg(x.j order by x.why <> '', not x.hrs, x.name), '[]') from (
    select t.display_name as name, w.why, h.hrs, jsonb_build_object('id', t.id, 'name', t.display_name, 'photo_url', t.photo_url, 'gender', t.gender, 'rating_avg', t.rating_avg, 'rating_count', t.rating_count,
      'fee', mb_spa_fee(v_uid, t.id, v_price), 'why', case when t.id = b.therapist_id then 'Already on this booking' else w.why end, 'in_hours', h.hrs) as j
    from mb_spa_members m join mb_therapists t on t.id = m.therapist_id
    cross join lateral (select mb_spa_why(v_uid, t.id, v_cust, v_start, v_end, v_area, v_gender, p_booking) as why) w
    cross join lateral (select exists (select 1 from mb_availability a where a.therapist_id = t.id and a.weekday = extract(dow from v_start at time zone 'Asia/Manila')::int
      and (v_start at time zone 'Asia/Manila')::time >= a.start_time and (v_end at time zone 'Asia/Manila')::time <= a.end_time) as hrs) h
    where m.spa_id = v_uid and m.status = 'active') x);
end $$;

create or replace function public.mb_spa_assign(p_request bigint, p_therapist uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner(); r mb_requests; v_why text; v_id bigint; v_end timestamptz; v_comm numeric; v_total numeric; v_name text; v_spa text;
begin
  select * into r from mb_requests where id = p_request and spa_id = v_uid for update;
  if not found or r.status <> 'open' or r.expires_at < now() then raise exception 'This request is already closed.'; end if;
  perform pg_advisory_xact_lock(hashtext('mb_booking_' || p_therapist::text));
  v_end := r.start_at + make_interval(mins => r.duration_min);
  v_why := mb_spa_why(v_uid, p_therapist, r.customer_id, r.start_at, v_end, r.area, r.gender, null);
  if v_why <> '' then raise exception 'This therapist cannot take it: %.', v_why; end if;
  if exists (select 1 from mb_bookings b where b.customer_id = r.customer_id and mb_booking_active(b.status, b.created_at) and b.start_at < v_end and b.end_at > r.start_at) then
    raise exception 'The customer already has another booking at this time.'; end if;
  v_comm := round(r.spa_price * mb_setting_int('commission_pct', 20) / 100.0);
  v_total := r.spa_price + r.spa_sur;
  perform set_config('mb.taking', '1', true);
  perform set_config('mb.promo_code', '', true);
  perform set_config('mb.cust_lat', '', true);
  perform set_config('mb.cust_lng', '', true);
  insert into mb_bookings (customer_id, therapist_id, service_id, type_name, duration_min, start_at, end_at, address, area, contact_phone, notes,
                           price, commission, therapist_earning, payment_method, status, spa_id, spa_fee)
  values (r.customer_id, p_therapist, null, r.type_name, r.duration_min, r.start_at, v_end, r.address, r.area, r.contact_phone, r.notes,
          r.spa_price, v_comm, r.spa_price - v_comm, 'gcash', 'pending', v_uid, mb_spa_fee(v_uid, p_therapist, r.spa_price)) returning id into v_id;
  -- exactly the price that the customer saw when they sent the request
  update mb_bookings set list_price = r.spa_price, price = v_total, time_surcharge = r.spa_sur, time_surcharge_label = r.spa_sur_label, therapist_earning = v_total - v_comm where id = v_id;
  update mb_bookings set status = 'confirmed', updated_at = now() where id = v_id;   -- becomes "waiting for payment"
  perform set_config('mb.taking', '', true);
  update mb_requests set status = 'taken', booking_id = v_id where id = r.id;
  select display_name into v_name from mb_therapists where id = p_therapist;
  select name into v_spa from mb_spas where id = v_uid;
  perform mb_notify(r.customer_id, '✅ ' || v_spa || ' accepted!', v_name || ' will come to you. Pay ₱' || to_char(v_total, 'FM999,999') || ' by GCash within ' || mb_setting_int('pay_minutes', 15) ||
    ' minutes to confirm your ' || r.type_name || ' on ' || mb_when(r.start_at) || '.', 'index.html#bookings');
  perform mb_notify(p_therapist, 'New job from ' || v_spa, r.type_name || ' ' || r.duration_min || ' min on ' || mb_when(r.start_at) || ', ' || r.area || '. Waiting for the customer to pay. Don''t go yet.', 'therapist.html#bookings');
  return mb_spa_bookings();
end $$;

create or replace function public.mb_spa_decline(p_request bigint, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner(); r mb_requests;
begin
  select * into r from mb_requests where id = p_request and spa_id = v_uid for update;
  if not found or r.status <> 'open' then raise exception 'This request is already closed.'; end if;
  update mb_requests set status = 'expired', expires_at = least(expires_at, now()), spa_note = left(coalesce(nullif(trim(p_reason), ''), 'No free therapist at that time.'), 200) where id = r.id returning * into r;
  perform mb_notify(r.customer_id, 'Booking not accepted', (select name from mb_spas where id = v_uid) || ' cannot take your ' || r.type_name || ' on ' || mb_when(r.start_at) || ': ' || r.spa_note || ' You paid nothing.', 'index.html#bookings');
  return mb_spa_bookings();
end $$;

-- send a different therapist. The customer can then cancel for free.
create or replace function public.mb_spa_change(p_booking bigint, p_therapist uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner(); b mb_bookings; v_why text; v_name text;
begin
  select * into b from mb_bookings where id = p_booking and spa_id = v_uid for update;
  if not found then raise exception 'Booking not found.'; end if;
  if b.status not in ('awaiting_payment','confirmed','on_the_way') or b.arrived_at is not null or not mb_booking_active(b.status, b.created_at) or b.end_at < now() then
    raise exception 'The therapist can no longer be changed.'; end if;
  if b.therapist_id = p_therapist then raise exception 'This therapist is already on this booking.'; end if;
  perform pg_advisory_xact_lock(hashtext('mb_booking_' || p_therapist::text));
  v_why := mb_spa_why(v_uid, p_therapist, b.customer_id, b.start_at, b.end_at, b.area, coalesce((select gender from mb_requests where booking_id = b.id), ''), b.id);
  if v_why <> '' then raise exception 'This therapist cannot take it: %.', v_why; end if;
  select display_name into v_name from mb_therapists where id = p_therapist;
  update mb_bookings set therapist_id = p_therapist, spa_fee = mb_spa_fee(v_uid, p_therapist, b.list_price), spa_alert = '', spa_changed_at = now(),
    status = case when status = 'on_the_way' then 'confirmed' else status end, updated_at = now() where id = b.id;
  perform mb_notify(b.therapist_id, 'Job given to another therapist', 'You no longer need to do the ' || b.type_name || ' on ' || mb_when(b.start_at) || '.', 'therapist.html#bookings');
  perform mb_notify(p_therapist, 'New job from ' || (select name from mb_spas where id = v_uid), b.type_name || ' ' || b.duration_min || ' min on ' || mb_when(b.start_at) || ', ' || b.area || '. ' ||
    case when b.status = 'awaiting_payment' then 'Waiting for the customer to pay. Don''t go yet.' else 'The customer already paid.' end, 'therapist.html#bookings');
  perform mb_notify(b.customer_id, 'Your therapist changed', v_name || ' will now do your ' || b.type_name || ' on ' || mb_when(b.start_at) || '. Same price. If you don''t want this, you can cancel for free before they leave.', 'index.html#bookings');
  return mb_spa_bookings();
end $$;

-- the spa cancels: the customer always gets everything back
create or replace function public.mb_spa_cancel(p_booking bigint, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner(); b mb_bookings;
begin
  select * into b from mb_bookings where id = p_booking and spa_id = v_uid for update;
  if not found then raise exception 'Booking not found.'; end if;
  if b.status not in ('awaiting_payment','confirmed','on_the_way') then raise exception 'This booking can no longer be cancelled.'; end if;
  if length(trim(coalesce(p_reason, ''))) < 3 then raise exception 'Please write a short reason for the customer.'; end if;
  update mb_bookings set status = 'cancelled', cancelled_by = 'spa', cancel_reason = left(trim(p_reason), 300), spa_alert = '', updated_at = now() where id = b.id;
  perform mb_queue_refund(b.id, 100, 'Cancelled by the spa', false);
  perform mb_notify(b.customer_id, 'Booking cancelled', 'The spa cancelled your ' || b.type_name || ' on ' || mb_when(b.start_at) || ': ' || trim(p_reason) ||
    case when b.paid_at is not null then ' You get a full refund.' else '' end, 'index.html#bookings');
  perform mb_notify(b.therapist_id, 'Job cancelled', 'Your spa cancelled the ' || b.type_name || ' on ' || mb_when(b.start_at) || '.', 'therapist.html#bookings');
  return mb_spa_bookings();
end $$;

-- 7. Therapist: "I can't do this job" (no strike, the spa sends somebody else)
create or replace function public.mb_spa_refuse(p_booking bigint, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); b mb_bookings;
begin
  select * into b from mb_bookings where id = p_booking and therapist_id = v_uid and spa_id is not null for update;
  if not found then raise exception 'Booking not found.'; end if;
  if b.status not in ('awaiting_payment','confirmed','on_the_way') then raise exception 'This step is not allowed right now.'; end if;
  if length(trim(coalesce(p_reason, ''))) < 3 then raise exception 'Please write a short reason for your spa.'; end if;
  update mb_bookings set spa_alert = left(trim(p_reason), 200), updated_at = now() where id = b.id;
  perform mb_notify(b.spa_id, '⚠️ Please choose another therapist', coalesce((select display_name from mb_therapists where id = v_uid), 'Your therapist') || ' cannot do the ' || b.type_name || ' on ' ||
    mb_when(b.start_at) || ': ' || trim(p_reason), 'spa.html#bookings');
  return jsonb_build_object('ok', true);
end $$;

-- 8. Keep the spa informed
create or replace function public.mb_bookings_spa_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_who text;
begin
  if new.spa_id is null or new.status is not distinct from old.status then return null; end if;
  select display_name into v_who from mb_therapists where id = new.therapist_id;
  if old.status = 'awaiting_payment' and new.status = 'confirmed' then
    perform mb_notify(new.spa_id, 'Customer paid ✅ booking confirmed', new.type_name || ' on ' || mb_when(new.start_at) || ' with ' || v_who || '.', 'spa.html#bookings');
  elsif new.status = 'completed' then
    perform mb_notify(new.spa_id, 'Massage completed ✅', v_who || ' finished the ' || new.type_name || ' on ' || mb_when(new.start_at) || '.', 'spa.html#bookings');
  elsif new.status = 'cancelled' and new.cancelled_by <> 'spa' then
    perform mb_notify(new.spa_id, 'Booking cancelled', new.type_name || ' on ' || mb_when(new.start_at) || ' with ' || v_who || '. ' ||
      case when new.cancel_reason = 'Payment not completed' then 'The customer did not pay.' when new.cancel_reason like 'Customer no-show%' then v_who || ' reported a customer no-show. Mira Wellness is checking it.'
           when new.cancelled_by = 'customer' then 'Cancelled by the customer.' else 'Cancelled by Mira Wellness.' end, 'spa.html#bookings');
  end if;
  return null;
end $$;
drop trigger if exists mb_bookings_spa_notify on public.mb_bookings;
create trigger mb_bookings_spa_notify after update of status on public.mb_bookings for each row execute function public.mb_bookings_spa_notify();

-- a therapist leaves or is removed: their coming spa jobs need another therapist
create or replace function public.mb_spa_members_left()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_n int;
begin
  update mb_bookings set spa_alert = 'No longer in your team' where spa_id = old.spa_id and therapist_id = old.therapist_id and status in ('awaiting_payment','confirmed') and start_at > now();
  get diagnostics v_n = row_count;
  if v_n > 0 and exists (select 1 from mb_spas where id = old.spa_id) then
    perform mb_notify(old.spa_id, '⚠️ Please choose another therapist', v_n || ' coming booking' || case when v_n > 1 then 's need' else ' needs' end || ' another therapist.', 'spa.html#bookings');
  end if;
  return null;
end $$;
drop trigger if exists mb_spa_members_left on public.mb_spa_members;
create trigger mb_spa_members_left after delete on public.mb_spa_members for each row execute function public.mb_spa_members_left();

-- 9. Who can call what
do $$ declare f text; begin
  foreach f in array array['mb_in_spa(uuid)','mb_spa_open(uuid)','mb_spa_fee(uuid,uuid,numeric)','mb_spa_why(uuid,uuid,uuid,timestamptz,timestamptz,text,text,bigint)','mb_spa_json(mb_bookings,text)',
    'mb_slots_raw(uuid,date,integer,text)','mb_spa_card(uuid,integer)','mb_requests_spa_notify()','mb_bookings_spa_notify()','mb_spa_members_left()'] loop
    execute 'revoke all on function public.' || f || ' from public, anon, authenticated';
  end loop;
  foreach f in array array['mb_spa_list(integer,text)','mb_spa_get(uuid)','mb_spa_slots(uuid,integer,date,text,text)'] loop   -- customers can look before they log in
    execute 'revoke all on function public.' || f || ' from public';
    execute 'grant execute on function public.' || f || ' to anon, authenticated';
  end loop;
  foreach f in array array['mb_spa_menu()','mb_spa_save_menu(text,text,text[],jsonb)','mb_spa_book(bigint,timestamptz,text,text,text,text,text)','mb_spa_bookings()','mb_spa_choices(bigint,bigint)',
    'mb_spa_assign(bigint,uuid)','mb_spa_decline(bigint,text)','mb_spa_change(bigint,uuid)','mb_spa_cancel(bigint,text)','mb_spa_refuse(bigint,text)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon';
    execute 'grant execute on function public.' || f || ' to authenticated';
  end loop;
end $$;

-- Check (should show ok = 1)
select case when to_regclass('public.mb_spa_services') is not null
             and (select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'mb_bookings' and column_name in ('spa_id','spa_fee','spa_alert','spa_changed_at')) = 4
             and not has_table_privilege('authenticated', 'public.mb_spa_services', 'select')
             and has_function_privilege('authenticated', 'public.mb_spa_assign(bigint,uuid)', 'execute')
             and not has_function_privilege('anon', 'public.mb_spa_assign(bigint,uuid)', 'execute')
             and not has_function_privilege('authenticated', 'public.mb_slots_raw(uuid,date,integer,text)', 'execute') then 1 else 0 end as ok;
