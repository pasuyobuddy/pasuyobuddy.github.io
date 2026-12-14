-- =====================================================================
-- Mira Wellness - evening / rush-hour / in-demand charges v1.46 (2026-12-14)
--
--   * Admin > Settings > "Time charges": a master switch, up to 4 time windows (name, from, to, extra P)
--     and an "In demand" switch that adds one extra amount to every booking.
--   * Times are Philippine time. A window may cross midnight (e.g. 22:00 to 02:00).
--   * The charge is decided by the START time of the booking, locked when it is created, added to the total
--     (GCash / deposit use the total). The therapist keeps 100% of it (commission is only on the massage price).
--   * Everything is OFF by default.
--
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- Needs v1.45 first.
-- =====================================================================

alter table public.mb_bookings add column if not exists time_surcharge numeric(10,2) not null default 0;
alter table public.mb_bookings add column if not exists time_surcharge_label text not null default '';

insert into public.mb_settings (key, value) values ('surge_on', '0') on conflict (key) do nothing;
insert into public.mb_settings (key, value) values ('surge_rules',
  '[{"label":"Evening","from":"18:00","to":"22:00","amount":100,"on":true},{"label":"Rush hour","from":"07:00","to":"09:00","amount":50,"on":true}]') on conflict (key) do nothing;
insert into public.mb_settings (key, value) values ('demand_on', '0') on conflict (key) do nothing;
insert into public.mb_settings (key, value) values ('demand_amount', '100') on conflict (key) do nothing;
insert into public.mb_settings (key, value) values ('demand_label', 'High demand') on conflict (key) do nothing;

-- the rules as saved (master switch applied)
create or replace function public.mb_surge_rules()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'on', coalesce((select value from mb_settings where key = 'surge_on'), '0') = '1',
    'rules', coalesce(nullif((select value from mb_settings where key = 'surge_rules'), '')::jsonb, '[]'::jsonb),
    'demand_on', coalesce((select value from mb_settings where key = 'demand_on'), '0') = '1',
    'demand_amount', coalesce(nullif((select value from mb_settings where key = 'demand_amount'), '')::numeric, 0),
    'demand_label', coalesce(nullif((select value from mb_settings where key = 'demand_label'), ''), 'High demand'));
$$;

-- what the customer app needs to label the time buttons (only active rules)
create or replace function public.mb_surge_public()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r jsonb := mb_surge_rules();
begin
  return jsonb_build_object(
    'rules', case when (r->>'on')::boolean then coalesce((select jsonb_agg(e) from jsonb_array_elements(r->'rules') e
                 where coalesce((e->>'on')::boolean, true) and coalesce((e->>'amount')::numeric, 0) > 0), '[]'::jsonb) else '[]'::jsonb end,
    'demand', case when (r->>'demand_on')::boolean and (r->>'demand_amount')::numeric > 0
                   then jsonb_build_object('amount', (r->>'demand_amount')::numeric, 'label', r->>'demand_label') else null end);
end $$;

-- the extra charge for a start time: {amount, label, items:[{label,amount}]}
create or replace function public.mb_surcharge_calc(p_start timestamptz)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r jsonb := mb_surge_rules(); e jsonb; t time; f time; o time; v_items jsonb := '[]'::jsonb; v_amt numeric := 0; v_hit boolean;
begin
  if p_start is null then return jsonb_build_object('amount', 0, 'label', '', 'items', v_items); end if;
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
  if (r->>'demand_on')::boolean and (r->>'demand_amount')::numeric > 0 then
    v_amt := v_amt + (r->>'demand_amount')::numeric;
    v_items := v_items || jsonb_build_array(jsonb_build_object('label', r->>'demand_label', 'amount', (r->>'demand_amount')::numeric));
  end if;
  return jsonb_build_object('amount', v_amt, 'items', v_items,
    'label', coalesce((select string_agg(i->>'label', ' + ') from jsonb_array_elements(v_items) i), ''));
end $$;

-- price preview with the time charge
create or replace function public.mb_quote_v4(p_service bigint, p_code text default '', p_addons bigint[] default null, p_lat numeric default null, p_lng numeric default null, p_start timestamptz default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare r jsonb; s jsonb;
begin
  r := mb_quote_v3(p_service, p_code, p_addons, p_lat, p_lng);
  if r is null then return null; end if;
  s := mb_surcharge_calc(p_start);
  return r || jsonb_build_object('price', (r->>'price')::numeric + (s->>'amount')::numeric,
      'surcharge', (s->>'amount')::numeric, 'surcharge_items', s->'items', 'surcharge_label', s->>'label');
end $$;

-- a new booking: lock the time charge into the price (runs after the other booking triggers)
create or replace function public.mb_bookings_surcharge()
returns trigger language plpgsql security definer set search_path = public as $$
declare s jsonb := mb_surcharge_calc(new.start_at); v_amt numeric := (s->>'amount')::numeric;
begin
  if v_amt > 0 then
    new.time_surcharge := v_amt;
    new.time_surcharge_label := left(s->>'label', 120);
    new.price := new.price + v_amt;
    new.therapist_earning := new.price - new.commission;
  end if;
  return new;
end $$;
drop trigger if exists mb_bookings_zsurcharge on public.mb_bookings;
create trigger mb_bookings_zsurcharge before insert on public.mb_bookings
  for each row execute function public.mb_bookings_surcharge();

-- admin: read / save
create or replace function public.mb_admin_surge()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return mb_surge_rules();
end $$;

create or replace function public.mb_admin_surge_save(p_on boolean, p_rules jsonb, p_demand_on boolean, p_demand_amount numeric, p_demand_label text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare e jsonb;
begin
  perform mb_require_admin();
  if jsonb_typeof(p_rules) <> 'array' or jsonb_array_length(p_rules) > 4 then raise exception 'Please give up to 4 time windows.'; end if;
  for e in select value from jsonb_array_elements(p_rules) loop
    if length(btrim(coalesce(e->>'label', ''))) = 0 then raise exception 'Each time window needs a name.'; end if;
    if (e->>'from')::time is null or (e->>'to')::time is null then raise exception 'Each time window needs a from and to time.'; end if;
    if coalesce((e->>'amount')::numeric, -1) < 0 or (e->>'amount')::numeric > 5000 then raise exception 'An extra charge must be between P0 and P5,000.'; end if;
  end loop;
  if coalesce(p_demand_amount, 0) < 0 or p_demand_amount > 5000 then raise exception 'The in-demand charge must be between P0 and P5,000.'; end if;
  insert into mb_settings (key, value) values ('surge_on', case when coalesce(p_on, false) then '1' else '0' end) on conflict (key) do update set value = excluded.value;
  insert into mb_settings (key, value) values ('surge_rules', p_rules::text) on conflict (key) do update set value = excluded.value;
  insert into mb_settings (key, value) values ('demand_on', case when coalesce(p_demand_on, false) then '1' else '0' end) on conflict (key) do update set value = excluded.value;
  insert into mb_settings (key, value) values ('demand_amount', coalesce(p_demand_amount, 0)::text) on conflict (key) do update set value = excluded.value;
  insert into mb_settings (key, value) values ('demand_label', left(coalesce(nullif(btrim(p_demand_label), ''), 'High demand'), 40)) on conflict (key) do update set value = excluded.value;
  return mb_surge_rules();
end $$;

-- the booking JSON (same as v1.35 + time charge)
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
                 from mb_profiles c where c.id = b.customer_id));
$$;

revoke all on function public.mb_surge_rules() from public;
revoke all on function public.mb_surcharge_calc(timestamptz) from public;
revoke all on function public.mb_admin_surge() from public;
revoke all on function public.mb_admin_surge_save(boolean, jsonb, boolean, numeric, text) from public;
revoke all on function public.mb_surge_public() from public;
revoke all on function public.mb_quote_v4(bigint, text, bigint[], numeric, numeric, timestamptz) from public;
grant execute on function public.mb_surge_public() to anon, authenticated;
grant execute on function public.mb_quote_v4(bigint, text, bigint[], numeric, numeric, timestamptz) to anon, authenticated;
grant execute on function public.mb_admin_surge() to authenticated;
grant execute on function public.mb_admin_surge_save(boolean, jsonb, boolean, numeric, text) to authenticated;

select case when exists (select 1 from pg_trigger where tgname = 'mb_bookings_zsurcharge')
             and pg_get_functiondef('public.mb_booking_json(public.mb_bookings,text)'::regprocedure) like '%time_surcharge%' then 1 else 0 end as ok;
