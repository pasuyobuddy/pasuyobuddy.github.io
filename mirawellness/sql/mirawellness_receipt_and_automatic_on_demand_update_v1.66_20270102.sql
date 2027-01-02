-- Mira Wellness v1.66: automatic on demand (more bookings than free therapists = a % on the massage), Mira's commission on it, and the email receipt.
-- It has everything of v1.65 inside, so v1.65 is not needed (it is fine if it was already run).
-- The new "mb-email" Edge Function must be deployed BEFORE this runs. Needs v1.64. Safe to run more than once. Automatic on demand starts OFF.
set lock_timeout = '15s';

-- ---------- 1. Columns and settings. Commission is also taken on the on-demand fee. Rush-hour and evening charges stay without commission. ----------
alter table public.mb_bookings add column if not exists demand_fee numeric(10,2) not null default 0;      -- part of time_surcharge
alter table public.mb_bookings add column if not exists time_rule_label text not null default '';        -- "Rush hour", "Evening"
alter table public.mb_bookings add column if not exists demand_pct numeric(5,2) not null default 0;
alter table public.mb_requests add column if not exists demand_pct numeric(5,2) not null default 0;      -- locked when the customer sends the request
-- the old fixed amount is gone: the switch now means "automatic", and it starts OFF
update public.mb_settings set value = '0' where key = 'demand_on' and not exists (select 1 from public.mb_settings where key = 'demand_max');
insert into public.mb_settings (key, value) values ('demand_on', '0'), ('demand_max', '10'), ('demand_force', '0') on conflict (key) do nothing;

-- the % a customer saw stays the same for 15 minutes
create table if not exists public.mb_demand_holds (
  user_id uuid not null references auth.users(id) on delete cascade,
  area text not null, start_at timestamptz not null, duration_min int not null,
  pct numeric(5,2) not null, until timestamptz not null,
  primary key (user_id, area, start_at, duration_min)
);
alter table public.mb_demand_holds enable row level security;
revoke all on public.mb_demand_holds from public, anon, authenticated;

-- evening and rush-hour charges only (on demand is worked out below)
create or replace function public.mb_surcharge_calc(p_start timestamptz)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r jsonb := mb_surge_rules(); e jsonb; t time; f time; o time; v_items jsonb := '[]'::jsonb; v_amt numeric := 0; v_hit boolean;
begin
  if p_start is null then return jsonb_build_object('amount', 0, 'demand', 0, 'label', '', 'items', v_items); end if;
  t := (p_start at time zone 'Asia/Manila')::time;
  if (r->>'on')::boolean then
    for e in select value from jsonb_array_elements(r->'rules') loop
      if not coalesce((e->>'on')::boolean, true) or coalesce((e->>'amount')::numeric, 0) <= 0 then continue; end if;
      f := (e->>'from')::time; o := (e->>'to')::time;
      v_hit := case when f <= o then t >= f and t < o else t >= f or t < o end;
      if v_hit then
        v_amt := v_amt + (e->>'amount')::numeric;
        v_items := v_items || jsonb_build_array(jsonb_build_object('label', e->>'label', 'amount', (e->>'amount')::numeric));
      end if;
    end loop;
  end if;
  return jsonb_build_object('amount', v_amt, 'demand', 0, 'items', v_items,
    'label', coalesce((select string_agg(i->>'label', ' + ') from jsonb_array_elements(v_items) i), ''));
end $$;

-- ---------- 2. Automatic on demand ----------
-- bookings = waiting ones + the new one. Not more than the free therapists: 0. More: 10%. 2 for each therapist: 20%, 3: 30% ... never above demand_max.
create or replace function public.mb_demand_step(p_waiting int, p_free int)
returns numeric language sql stable security definer set search_path = public as $$
  select case when p_waiting + 1 <= greatest(p_free, 1) then 0
    else least(mb_setting_int('demand_max', 10), 10 * greatest(1, (p_waiting + 1) / greatest(p_free, 1))) end::numeric;
$$;

-- waiting = nobody accepted yet, same area, overlapping time, not the customer's own. free = therapists of the area who can still take that time
-- (a therapist who was asked but did not answer yet still counts, because that booking is counted as waiting too).
create or replace function public.mb_demand_core(p_area text, p_date date, p_duration int, p_user uuid, p_start timestamptz default null)
returns table (t timestamptz, waiting int, free int, pct numeric) language sql stable security definer set search_path = public as $$
  with w as materialized (
    select r.start_at s, r.start_at + make_interval(mins => r.duration_min) e, null::uuid th from mb_requests r
     where r.spa_id is null and r.area = p_area and r.status = 'open' and r.expires_at > now() and r.customer_id is distinct from p_user
    union all
    select b.start_at, b.end_at, b.therapist_id from mb_bookings b
     where b.spa_id is null and b.area = p_area and b.status = 'pending' and mb_booking_active(b.status, b.created_at) and b.customer_id is distinct from p_user
  ), th as (
    select t.id from mb_therapists t where t.status = 'approved' and not mb_in_spa(t.id) and t.id is distinct from p_user
       and (t.area = p_area or p_area = any(t.service_areas)) and exists (select 1 from mb_services s where s.therapist_id = t.id and s.active)
  ), sl as materialized (
    select th.id, x.v::timestamptz as at from th, lateral jsonb_array_elements_text(mb_slots_raw(th.id, p_date, p_duration, p_area)) x(v)
  ), ts as (select p_start as at where p_start is not null union select sl.at from sl where p_start is null
  ), n as (
    select ts.at, (select count(*) from w where w.s < ts.at + make_interval(mins => p_duration) and w.e > ts.at)::int as wn,
      (select count(*) from th where exists (select 1 from sl where sl.id = th.id and sl.at = ts.at)
          or exists (select 1 from w where w.th = th.id and w.s < ts.at + make_interval(mins => p_duration) and w.e > ts.at))::int as fn
    from ts)
  select n.at, n.wn, n.fn, mb_demand_step(n.wn, n.fn) from n;
$$;

-- the % for one customer and time. p_hold = remember it for 15 minutes, so the price they saw does not change
create or replace function public.mb_demand_pct(p_user uuid, p_area text, p_start timestamptz, p_duration int, p_hold boolean default false)
returns numeric language plpgsql volatile security definer set search_path = public as $$
declare v numeric;
begin
  if mb_setting_int('demand_on', 0) <> 1 or p_start is null or p_duration is null or coalesce(p_area, '') = '' then return 0; end if;
  select pct into v from mb_demand_holds where user_id = p_user and area = p_area and start_at = p_start and duration_min = p_duration and until > now();
  if found then return v; end if;
  if mb_setting_int('demand_force', 0) > 0 then v := mb_setting_int('demand_force', 0);
  else select c.pct into v from mb_demand_core(p_area, (p_start at time zone 'Asia/Manila')::date, p_duration, p_user, p_start) c; end if;
  v := coalesce(v, 0);
  if p_hold and p_user is not null then
    delete from mb_demand_holds where user_id = p_user and until <= now();
    insert into mb_demand_holds (user_id, area, start_at, duration_min, pct, until) values (p_user, p_area, p_start, p_duration, v, now() + interval '15 minutes')
      on conflict (user_id, area, start_at, duration_min) do nothing;
  end if;
  return v;
end $$;

-- on demand and rush hour are not added together: only the higher one
create or replace function public.mb_charge_calc(p_start timestamptz, p_pct numeric, p_base numeric)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare s jsonb := mb_surcharge_calc(p_start); v numeric := round(greatest(0, coalesce(p_base, 0)) * coalesce(p_pct, 0) / 100.0); v_label text;
begin
  if v <= 0 or v < (s->>'amount')::numeric then return s || jsonb_build_object('pct', 0); end if;
  v_label := 'On demand (+' || trim_scale(p_pct) || '%)';
  return jsonb_build_object('amount', v, 'demand', v, 'pct', p_pct, 'label', v_label, 'items', jsonb_build_array(jsonb_build_object('label', v_label, 'amount', v, 'pct', p_pct)));
end $$;

-- customer app: {start time: %} of one day, only the times that have it
create or replace function public.mb_demand_day(p_area text, p_date date, p_duration int)
returns jsonb language sql stable security definer set search_path = public as $$
  select case when mb_setting_int('demand_on', 0) <> 1 then '{}'::jsonb else
    (select coalesce(jsonb_object_agg(to_char(x.t at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), x.p), '{}') from (
      select c.t, coalesce(h.pct, nullif(mb_setting_int('demand_force', 0), 0), c.pct) as p
      from mb_demand_core(p_area, p_date, p_duration, auth.uid()) c
      left join mb_demand_holds h on h.user_id = auth.uid() and h.area = p_area and h.start_at = c.t and h.duration_min = p_duration and h.until > now()) x
     where x.p > 0) end;
$$;

-- customer app, "any therapist": the % for the chosen time, kept for 15 minutes
create or replace function public.mb_demand_check(p_area text, p_start timestamptz, p_duration int)
returns numeric language sql volatile security definer set search_path = public as $$ select mb_demand_pct(auth.uid(), p_area, p_start, p_duration, true); $$;

create or replace function public.mb_quote_v5(p_service bigint, p_code text default '', p_addons bigint[] default null, p_lat numeric default null, p_lng numeric default null,
                                              p_start timestamptz default null, p_area text default '')
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare r jsonb; s jsonb;
begin
  r := mb_quote_v3(p_service, p_code, p_addons, p_lat, p_lng);
  if r is null then return null; end if;
  s := mb_charge_calc(p_start, mb_demand_pct(auth.uid(), p_area, p_start, (select duration_min from mb_services where id = p_service), true),
                      (r->>'price')::numeric - coalesce((r->>'travel_fee')::numeric, 0));
  return r || jsonb_build_object('price', (r->>'price')::numeric + (s->>'amount')::numeric,
      'surcharge', (s->>'amount')::numeric, 'surcharge_items', s->'items', 'surcharge_label', s->>'label', 'demand_pct', (s->>'pct')::numeric);
end $$;

-- a request to nearby therapists: the % is locked now, not when somebody accepts. Sent again after a "not accepted": same % as before
create or replace function public.mb_requests_demand()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.demand_pct := case when new.spa_id is not null then 0
    when new.from_booking is not null then coalesce((select demand_pct from mb_bookings where id = new.from_booking), 0)
    else mb_demand_pct(new.customer_id, new.area, new.start_at, new.duration_min) end;
  return new;
end $$;
drop trigger if exists mb_requests_demand on public.mb_requests;
create trigger mb_requests_demand before insert on public.mb_requests for each row execute function public.mb_requests_demand();

create or replace function public.mb_demand_commission(p_fee numeric, p_repeat boolean)
returns numeric language sql stable security definer set search_path = public as $$
  select round(greatest(0, coalesce(p_fee, 0)) * case when p_repeat then mb_setting_int('repeat_pct', 5) else mb_setting_int('commission_pct', 20) end / 100.0, 2);
$$;

create or replace function public.mb_bookings_surcharge()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_pct numeric := 0; s jsonb; v_amt numeric; v_dem numeric;
begin
  if new.spa_id is null then   -- a taken request brings its own locked %
    v_pct := coalesce(nullif(current_setting('mb.demand_pct', true), '')::numeric, mb_demand_pct(new.customer_id, new.area, new.start_at, new.duration_min));
  end if;
  s := mb_charge_calc(new.start_at, v_pct, new.price - coalesce(new.travel_fee, 0));
  v_amt := (s->>'amount')::numeric; v_dem := (s->>'demand')::numeric;
  new.demand_pct := v_pct;
  if v_amt > 0 then
    new.time_surcharge := v_amt;
    new.time_surcharge_label := left(s->>'label', 120);
    new.demand_fee := v_dem;
    new.time_rule_label := case when v_dem > 0 then '' else left(s->>'label', 120) end;
    if new.spa_id is null then new.commission := new.commission + mb_demand_commission(v_dem, coalesce(new.repeat_off, 0) > 0); end if;
    new.price := new.price + v_amt;
    new.therapist_earning := new.price - new.commission;
  end if;
  return new;
end $$;

create or replace function public.mb_open_requests()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); v_pct int := mb_setting_int('commission_pct', 20);
        v_online boolean := coalesce((select value from mb_settings where key = 'online_payments'), '') in ('test','live');
begin
  return (select coalesce(jsonb_agg(mb_req_json(r) || jsonb_build_object(
             'customer_name', (select full_name from mb_profiles where id = r.customer_id), 'address', r.address, 'notes', left(r.notes, 140),
             'list_price', c.list, 'discount', c.disc, 'discount_label', c.label, 'time_surcharge', c.sur, 'time_surcharge_label', c.sur_label,
             'price', t.total, 'commission', c.comm, 'earning', t.total - c.comm, 'repeat', c.rep > 0,
             'deposit_amount', case when r.payment_method = 'cash' and v_online then least(t.total, greatest(0, mb_setting_int('deposit_amount', 0))) else 0 end
           ) order by r.start_at), '[]')
          from mb_requests r
          join lateral (select mb_req_service(r, v_uid) as sid) q on q.sid is not null
          join lateral (select mb_price_calc(r.customer_id, q.sid, r.code, null) as p) x0 on true
          join lateral (select x0.p as p, mb_charge_calc(r.start_at, r.demand_pct, (x0.p->>'list_price')::numeric - (x0.p->>'discount')::numeric) as s) x on true
          join lateral (select mb_repeat_off(r.customer_id, v_uid, (x.p->>'list_price')::numeric) as rep) z on true
          join lateral (select (x.p->>'list_price')::numeric as list, (x.p->>'discount')::numeric as disc, x.p->>'label' as label,
                               (x.s->>'amount')::numeric as sur, x.s->>'label' as sur_label, z.rep as rep,
                               round((x.p->>'list_price')::numeric * v_pct / 100.0) - (x.p->>'discount_mira')::numeric - z.rep
                                 + mb_demand_commission(coalesce((x.s->>'demand')::numeric, 0), z.rep > 0) as comm) c on true
          join lateral (select c.list - c.disc + c.sur as total) t on true
          where r.status = 'open' and r.expires_at > now());
end $$;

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
  perform set_config('mb.demand_pct', r.demand_pct::text, true);
  insert into mb_bookings (customer_id, therapist_id, service_id, type_name, duration_min, start_at, end_at, address, area, contact_phone, notes,
                           price, commission, therapist_earning, payment_method, status, deposit_amount)
  values (r.customer_id, v_uid, s.id, r.type_name, s.duration_min, r.start_at, r.start_at + make_interval(mins => s.duration_min), r.address, r.area,
          r.contact_phone, r.notes, s.price, round(s.price * v_pct / 100.0), s.price - round(s.price * v_pct / 100.0), r.payment_method, 'pending', v_dep)
  returning id into v_id;
  perform set_config('mb.promo_code', '', true);
  perform set_config('mb.demand_pct', '', true);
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

create or replace function public.mb_surge_rules()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'on', coalesce((select value from mb_settings where key = 'surge_on'), '0') = '1',
    'rules', coalesce(nullif((select value from mb_settings where key = 'surge_rules'), '')::jsonb, '[]'::jsonb),
    'demand_on', coalesce((select value from mb_settings where key = 'demand_on'), '0') = '1',
    'demand_amount', coalesce(nullif((select value from mb_settings where key = 'demand_amount'), '')::numeric, 0),
    'demand_max', mb_setting_int('demand_max', 10), 'demand_force', mb_setting_int('demand_force', 0),
    'demand_label', coalesce(nullif((select value from mb_settings where key = 'demand_label'), ''), 'High demand'));
$$;

create or replace function public.mb_surge_public()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r jsonb := mb_surge_rules();
begin
  return jsonb_build_object(
    'rules', case when (r->>'on')::boolean then coalesce((select jsonb_agg(e) from jsonb_array_elements(r->'rules') e
                 where coalesce((e->>'on')::boolean, true) and coalesce((e->>'amount')::numeric, 0) > 0), '[]'::jsonb) else '[]'::jsonb end,
    'demand', null);
end $$;

create or replace function public.mb_admin_demand_save(p_on boolean, p_max int, p_force int)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  if coalesce(p_max, 0) not between 1 and 50 then raise exception 'The highest on-demand charge must be from 1%% to 50%%.'; end if;
  if coalesce(p_force, 0) not between 0 and 50 then raise exception 'Use 0%% (automatic) up to 50%%.'; end if;
  insert into mb_settings (key, value) values ('demand_on', case when coalesce(p_on, false) then '1' else '0' end), ('demand_max', p_max::text), ('demand_force', coalesce(p_force, 0)::text)
    on conflict (key) do update set value = excluded.value;
  return mb_surge_rules();
end $$;

-- Admin: where bookings are waiting now, and what the next customer would pay (also shown while it is OFF)
create or replace function public.mb_admin_demand_now()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object('area', g.area, 'start_at', g.start_at, 'waiting', c.waiting, 'free', c.free, 'pct', c.pct) order by c.pct desc, g.start_at), '[]')
    from (select u.area, u.start_at, max(u.d) d from (
            select area, start_at, duration_min d from mb_requests where spa_id is null and status = 'open' and expires_at > now()
            union all select area, start_at, duration_min from mb_bookings where spa_id is null and status = 'pending' and mb_booking_active(status, created_at)) u
          group by 1, 2 order by 2 limit 10) g,
    lateral mb_demand_core(g.area, (g.start_at at time zone 'Asia/Manila')::date, g.d, null, g.start_at) c);
end $$;

-- ---------- 3. Email receipt ----------
insert into public.mb_settings (key, value) values ('receipt_emails', '1') on conflict (key) do nothing;

alter table public.mb_emails drop constraint if exists mb_emails_kind_check;
alter table public.mb_emails add constraint mb_emails_kind_check check (kind in ('therapist_new','spa_new','customer_new','admin_new','customer_receipt'));

-- one receipt for each completed booking. Never stops a booking: any problem is ignored.
create or replace function public.mb_bookings_receipt()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_tr numeric := coalesce(new.travel_fee, 0); v_ts numeric := coalesce(new.time_surcharge, 0); v_od numeric := least(coalesce(new.demand_fee, 0), coalesce(new.time_surcharge, 0));
begin
  if new.status <> 'completed' or old.status is not distinct from 'completed' then return null; end if;
  if coalesce((select value from mb_settings where key = 'receipt_emails'), '0') <> '1' then return null; end if;
  if exists (select 1 from mb_emails where user_id = new.customer_id and kind = 'customer_receipt' and data->>'ref' = '#' || new.id) then return null; end if;
  -- the professional fee already has the add-ons in it and the discount taken off, so the lines always add up to the total
  perform mb_queue_email(new.customer_id, 'customer_receipt', jsonb_build_object('ref', '#' || new.id, 'type', new.type_name, 'duration', new.duration_min,
    'when', to_char(new.start_at at time zone 'Asia/Manila', 'FMMonth FMDD, YYYY, FMHH12:MI AM'),
    'therapist', coalesce((select display_name from mb_therapists where id = new.therapist_id), ''),
    'prof', new.price - v_tr - v_ts, 'transpo', v_tr, 'ondemand', v_od, 'rush', v_ts - v_od, 'rush_label', coalesce(nullif(new.time_rule_label, ''), 'Rush hour'), 'total', new.price, 'taxed', new.tax_amount > 0,
    'online', new.payment_method = 'gcash'));
  return null;
exception when others then
  raise warning 'mb_bookings_receipt: %', sqlerrm; return null;
end $$;
drop trigger if exists mb_bookings_receipt on public.mb_bookings;
create trigger mb_bookings_receipt after update of status on public.mb_bookings for each row execute function public.mb_bookings_receipt();

create or replace function public.mb_admin_save_receipt(p_key text, p_value text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v text := trim(coalesce(p_value, ''));
begin
  perform mb_require_admin();
  if p_key is distinct from 'receipt_emails' then raise exception 'Unknown setting.'; end if;
  if v not in ('0', '1') then raise exception 'Use 1 (on) or 0 (off).'; end if;
  insert into mb_settings (key, value) values (p_key, v) on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.mb_bookings_receipt(), public.mb_bookings_surcharge(), public.mb_demand_commission(numeric, boolean), public.mb_surcharge_calc(timestamptz),
  public.mb_demand_step(int, int), public.mb_demand_core(text, date, int, uuid, timestamptz), public.mb_demand_pct(uuid, text, timestamptz, int, boolean),
  public.mb_charge_calc(timestamptz, numeric, numeric), public.mb_requests_demand() from public, anon, authenticated;
revoke all on function public.mb_admin_demand_save(boolean, int, int), public.mb_admin_demand_now(), public.mb_take_request(bigint) from public, anon;
grant execute on function public.mb_admin_demand_save(boolean, int, int), public.mb_admin_demand_now(), public.mb_take_request(bigint) to authenticated;
revoke all on function public.mb_demand_day(text, date, int), public.mb_demand_check(text, timestamptz, int), public.mb_quote_v5(bigint, text, bigint[], numeric, numeric, timestamptz, text) from public;
grant execute on function public.mb_demand_day(text, date, int), public.mb_demand_check(text, timestamptz, int), public.mb_quote_v5(bigint, text, bigint[], numeric, numeric, timestamptz, text) to anon, authenticated;
revoke all on function public.mb_admin_save_receipt(text, text), public.mb_open_requests() from public, anon;
grant execute on function public.mb_admin_save_receipt(text, text), public.mb_open_requests() to authenticated;

-- Check (should show ok = 1)
select case when exists (select 1 from public.mb_settings where key = 'receipt_emails')
             and exists (select 1 from pg_trigger where tgname = 'mb_bookings_receipt')
             and exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'mb_bookings' and column_name = 'demand_fee')
             and exists (select 1 from pg_trigger where tgname = 'mb_requests_demand')
             and exists (select 1 from public.mb_settings where key = 'demand_max')
             and has_function_privilege('anon', 'public.mb_quote_v5(bigint, text, bigint[], numeric, numeric, timestamptz, text)', 'execute')
             and not has_function_privilege('anon', 'public.mb_admin_demand_save(boolean, int, int)', 'execute')
             and not has_function_privilege('authenticated', 'public.mb_demand_pct(uuid, text, timestamptz, int, boolean)', 'execute')
             and has_function_privilege('authenticated', 'public.mb_admin_save_receipt(text, text)', 'execute')
             and not has_function_privilege('anon', 'public.mb_admin_save_receipt(text, text)', 'execute')
             and not has_function_privilege('authenticated', 'public.mb_bookings_receipt()', 'execute') then 1 else 0 end as ok;
