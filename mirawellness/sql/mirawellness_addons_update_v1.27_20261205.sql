-- =====================================================================
-- Mira Wellness - add-on services (hot stone, ventosa ...) v1.27 (2026-12-05)
--
-- What it does:
--   * Admin keeps a menu of add-ons (name, icon, suggested price) - Admin > Settings > Add-ons.
--   * Each therapist turns on the add-ons they offer and sets THEIR OWN price (Services page).
--   * The customer can tick add-ons when booking. They are part of the total:
--     GCash / deposit, discounts, vouchers, commission and cancellation fees all use the total.
--   * The therapist sees the add-ons on the booking.
--   (This first version does not add extra minutes to the booking.)
--
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- Needs v1.26 first.
-- =====================================================================

create table if not exists public.mb_addons (
  id bigserial primary key,
  name text not null,
  icon text not null default '✨',
  suggest_price numeric(10,2) not null default 100,
  active boolean not null default true,
  sort int not null default 0
);
create table if not exists public.mb_therapist_addons (
  therapist_id uuid not null references public.mb_therapists(id) on delete cascade,
  addon_id bigint not null references public.mb_addons(id) on delete cascade,
  price numeric(10,2) not null,
  enabled boolean not null default true,
  primary key (therapist_id, addon_id)
);
alter table public.mb_addons enable row level security;
alter table public.mb_therapist_addons enable row level security;
revoke all on public.mb_addons from anon, authenticated;
revoke all on public.mb_therapist_addons from anon, authenticated;

alter table public.mb_bookings add column if not exists addons jsonb not null default '[]'::jsonb;
alter table public.mb_bookings add column if not exists addons_total numeric(10,2) not null default 0;

insert into public.mb_addons (name, icon, suggest_price, sort)
select v.name, v.icon, v.price, v.sort from (values
  ('Hot stone', '🔥', 200, 1), ('Ventosa (cupping)', '🫙', 150, 2), ('Aromatherapy oil', '🌿', 100, 3),
  ('Foot scrub', '🦶', 150, 4), ('Hot compress', '♨️', 100, 5)) as v(name, icon, price, sort)
where not exists (select 1 from public.mb_addons);

-- the valid add-ons for a service: [{id,name,icon,price}] (only ones the therapist offers)
create or replace function public.mb_addons_pick(p_service bigint, p_csv text)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'name', a.name, 'icon', a.icon, 'price', ta.price) order by a.sort, a.id), '[]'::jsonb)
  from mb_services s
  join mb_therapist_addons ta on ta.therapist_id = s.therapist_id and ta.enabled
  join mb_addons a on a.id = ta.addon_id and a.active
  where s.id = p_service and coalesce(p_csv, '') ~ '^[0-9,]*$'
    and a.id = any(string_to_array(nullif(coalesce(p_csv, ''), ''), ',')::bigint[]);
$$;

-- therapist: my menu and saving one add-on
create or replace function public.mb_my_addons()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'name', a.name, 'icon', a.icon, 'suggest', a.suggest_price,
         'price', coalesce(ta.price, a.suggest_price), 'enabled', coalesce(ta.enabled, false)) order by a.sort, a.id), '[]'::jsonb)
  from mb_addons a left join mb_therapist_addons ta on ta.addon_id = a.id and ta.therapist_id = auth.uid()
  where a.active;
$$;

create or replace function public.mb_save_my_addon(p_addon bigint, p_price numeric, p_enabled boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from mb_therapists where id = auth.uid()) then raise exception 'Therapists only.'; end if;
  if not exists (select 1 from mb_addons where id = p_addon and active) then raise exception 'This add-on is not available.'; end if;
  if coalesce(p_enabled, false) and (coalesce(p_price, 0) < 20 or p_price > 3000) then raise exception 'Add-on price: ₱20 to ₱3,000.'; end if;
  insert into mb_therapist_addons (therapist_id, addon_id, price, enabled)
  values (auth.uid(), p_addon, greatest(20, least(3000, coalesce(p_price, 100))), coalesce(p_enabled, false))
  on conflict (therapist_id, addon_id) do update set price = excluded.price, enabled = excluded.enabled;
  return mb_my_addons();
end $$;

-- customer: what this therapist offers
create or replace function public.mb_therapist_addons(p_therapist uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'name', a.name, 'icon', a.icon, 'price', ta.price) order by a.sort, a.id), '[]'::jsonb)
  from mb_therapist_addons ta join mb_addons a on a.id = ta.addon_id and a.active
  where ta.therapist_id = p_therapist and ta.enabled;
$$;

-- admin: the menu
create or replace function public.mb_admin_addons()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'name', a.name, 'icon', a.icon, 'suggest', a.suggest_price, 'active', a.active,
            'therapists', (select count(*) from mb_therapist_addons ta where ta.addon_id = a.id and ta.enabled),
            'used', (select count(*) from mb_bookings b where b.addons @> jsonb_build_array(jsonb_build_object('id', a.id)) and b.status = 'completed'))
          order by a.sort, a.id), '[]'::jsonb) from mb_addons a);
end $$;

create or replace function public.mb_admin_save_addon(p_id bigint, p_name text, p_icon text, p_suggest numeric, p_active boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  if length(trim(coalesce(p_name, ''))) < 2 then raise exception 'Please enter the add-on name.'; end if;
  if coalesce(p_suggest, 0) < 20 or p_suggest > 3000 then raise exception 'Suggested price: ₱20 to ₱3,000.'; end if;
  if p_id is null then
    insert into mb_addons (name, icon, suggest_price, active, sort)
    values (left(trim(p_name), 40), left(coalesce(nullif(trim(p_icon), ''), '✨'), 8), p_suggest, coalesce(p_active, true), coalesce((select max(sort) from mb_addons), 0) + 1);
  else
    update mb_addons set name = left(trim(p_name), 40), icon = left(coalesce(nullif(trim(p_icon), ''), '✨'), 8), suggest_price = p_suggest, active = coalesce(p_active, true) where id = p_id;
  end if;
  return mb_admin_addons();
end $$;

-- price preview with add-ons (volatile: it sets a session value for the price function)
create or replace function public.mb_quote_v2(p_service bigint, p_code text default '', p_addons bigint[] default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare r jsonb;
begin
  perform set_config('mb.addon_ids', array_to_string(coalesce(p_addons, '{}'::bigint[]), ','), true);
  r := mb_price_calc(auth.uid(), p_service, p_code, null);
  perform set_config('mb.addon_ids', '', true);
  return r;
end $$;

-- booking with add-ons
create or replace function public.mb_create_booking_v4(p_service bigint, p_start timestamptz, p_address text, p_area text, p_phone text,
                                                       p_notes text default '', p_payment text default 'cash', p_code text default '', p_addons bigint[] default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r jsonb;
begin
  perform set_config('mb.addon_ids', array_to_string(coalesce(p_addons, '{}'::bigint[]), ','), true);
  r := mb_create_booking_v3(p_service, p_start, p_address, p_area, p_phone, p_notes, p_payment, p_code);
  perform set_config('mb.addon_ids', '', true);
  return r;
end $$;

-- Updated functions (same as before + add-ons) ---------------------------------------------------
create or replace function public.mb_price_calc(p_customer uuid, p_service bigint, p_code text default '', p_skip bigint default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  s record; c record; pr record; v mb_vouchers;
  v_code text := upper(trim(coalesce(p_code,'')));
  v_list numeric; v_camp numeric := 0; v_camp_t numeric := 0; v_promo numeric := 0; v_vou numeric := 0;
  v_after numeric; v_floor numeric; v_label text := ''; v_vlabel text := ''; v_err text := '';
  v_cid bigint; v_pid bigint; v_vid bigint; v_new boolean := mb_is_new_customer(p_customer, p_skip);
  v_addons jsonb := '[]'::jsonb;
  v_max numeric := coalesce(nullif((select value from mb_settings where key = 'promo_max_pct'),'')::numeric, 30);
begin
  select sv.id, sv.price, sv.therapist_id, sv.type_id into s from mb_services sv where sv.id = p_service;
  if not found then return null; end if;
  v_addons := mb_addons_pick(p_service, coalesce(current_setting('mb.addon_ids', true), ''));
  v_list := s.price + coalesce((select sum((e->>'price')::numeric) from jsonb_array_elements(v_addons) e), 0);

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
    'list_price', v_list, 'addons', v_addons, 'addons_total', v_list - s.price,
    'campaign_off', v_camp, 'promo_off', v_promo, 'voucher_off', v_vou,
    'discount', v_camp + v_promo + v_vou,
    'discount_therapist', v_camp_t + v_promo,
    'discount_mira', (v_camp - v_camp_t) + v_vou,
    'price', v_list - v_camp - v_promo - v_vou,
    'campaign_id', v_cid, 'promo_id', v_pid, 'voucher_id', v_vid,
    'label', v_label, 'code_error', v_err,
    'code_ok', v_code <> '' and v_err = '');
end $$;

create or replace function public.mb_bookings_discount()
returns trigger language plpgsql security definer set search_path = public as $$
declare q jsonb; v_pct int := mb_setting_int('commission_pct', 20); v_comm numeric; v_code text := coalesce(current_setting('mb.promo_code', true), '');
begin
  q := mb_price_calc(new.customer_id, new.service_id, v_code, null);
  if q is null then return new; end if;
  if v_code <> '' and (q->>'code_error') <> '' then raise exception '%', q->>'code_error'; end if;
  new.addons := coalesce(q->'addons', '[]'::jsonb);
  new.addons_total := coalesce((q->>'addons_total')::numeric, 0);
  if (q->>'discount')::numeric <= 0 and new.addons_total <= 0 then
    new.list_price := new.price; return new;
  end if;
  v_comm := round((q->>'list_price')::numeric * v_pct / 100.0);
  new.list_price := (q->>'list_price')::numeric;
  new.discount := (q->>'discount')::numeric;
  new.discount_therapist := (q->>'discount_therapist')::numeric;
  new.discount_mira := (q->>'discount_mira')::numeric;
  new.price := (q->>'price')::numeric;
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
                    'phone', case when p_as in ('customer','admin') and b.status in ('confirmed','on_the_way','in_progress') then tp.phone else null end)
                  from mb_therapists t join mb_profiles tp on tp.id = t.id where t.id = b.therapist_id),
    'customer', (select jsonb_build_object('id', c.id, 'name', c.full_name,
                    'phone', case when p_as = 'admin' or b.status in ('pending','confirmed','on_the_way','in_progress') then b.contact_phone else null end)
                 from mb_profiles c where c.id = b.customer_id));
$$;

-- permissions ---------------------------------------------------------------------------------
revoke all on function public.mb_addons_pick(bigint, text) from public, anon, authenticated;
revoke all on function public.mb_my_addons() from public, anon;
grant execute on function public.mb_my_addons() to authenticated;
revoke all on function public.mb_save_my_addon(bigint, numeric, boolean) from public, anon;
grant execute on function public.mb_save_my_addon(bigint, numeric, boolean) to authenticated;
grant execute on function public.mb_therapist_addons(uuid) to anon, authenticated;
revoke all on function public.mb_admin_addons() from public, anon;
grant execute on function public.mb_admin_addons() to authenticated;
revoke all on function public.mb_admin_save_addon(bigint, text, text, numeric, boolean) from public, anon;
grant execute on function public.mb_admin_save_addon(bigint, text, text, numeric, boolean) to authenticated;
grant execute on function public.mb_quote_v2(bigint, text, bigint[]) to anon, authenticated;
revoke all on function public.mb_create_booking_v4(bigint, timestamptz, text, text, text, text, text, text, bigint[]) from public, anon;
grant execute on function public.mb_create_booking_v4(bigint, timestamptz, text, text, text, text, text, text, bigint[]) to authenticated;
revoke all on function public.mb_price_calc(uuid, bigint, text, bigint) from public, anon, authenticated;
revoke all on function public.mb_bookings_discount() from public, anon, authenticated;

select case when exists (select 1 from pg_proc where proname = 'mb_create_booking_v4')
             and exists (select 1 from pg_proc where proname = 'mb_quote_v2')
             and exists (select 1 from information_schema.columns where table_name = 'mb_bookings' and column_name = 'addons_total')
             and (select count(*) from mb_addons) > 0 then 1 else 0 end as ok;
