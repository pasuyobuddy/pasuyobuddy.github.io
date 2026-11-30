-- =====================================================================
-- Mira Wellness - vouchers, campaigns & therapist promos v1.21 (2026-11-30)
--
-- What it does:
--   * VOUCHERS (admin): codes like WELCOME100. ₱ off or % off (with max),
--     min. booking, dates, total uses, uses per customer, new customers only.
--     Mira Wellness pays the voucher (taken from its commission).
--   * CAMPAIGNS (admin): e.g. "12.12 Relax Sale" 15% off. Therapists choose to
--     JOIN. Joined therapists get a badge, the top of the list and the home banner.
--     The discount is shared: therapist pays X% of it, Mira Wellness the rest.
--   * PROMOS (therapist): their own % off, automatic or with a code, for all or
--     some services. The therapist pays it. Admin sets the max % (default 30).
--   * Order: campaign OR promo (the bigger one), then a voucher on top.
--     Everything is calculated on the server when the booking is made.
--     The booking price becomes the price after discount (GCash charges that).
--     Cancelled / declined / unpaid bookings give the voucher back.
--
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- =====================================================================

-- 1. Tables -------------------------------------------------------------------
create table if not exists public.mb_vouchers (
  id          bigserial primary key,
  code        text not null,
  title       text not null default '',
  kind        text not null default 'amount' check (kind in ('amount','pct')),
  value       numeric(10,2) not null check (value > 0),
  max_off     numeric(10,2),                     -- for % vouchers (null = no max)
  min_price   numeric(10,2) not null default 0,
  starts_at   timestamptz,
  ends_at     timestamptz,
  max_uses    int,                               -- null = no limit
  per_user    int not null default 1,
  new_only    boolean not null default false,
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);
create unique index if not exists mb_vouchers_code on public.mb_vouchers (upper(code));

create table if not exists public.mb_campaigns (
  id            bigserial primary key,
  name          text not null,
  description   text not null default '',
  pct           numeric(5,2) not null check (pct > 0 and pct <= 90),   -- customer discount %
  max_off       numeric(10,2),
  therapist_share numeric(5,2) not null default 100 check (therapist_share between 0 and 100), -- % of the discount the therapist pays
  starts_at     timestamptz not null,
  ends_at       timestamptz not null,
  active        boolean not null default true,
  created_at    timestamptz not null default now()
);
create table if not exists public.mb_campaign_members (
  campaign_id   bigint not null references public.mb_campaigns(id) on delete cascade,
  therapist_id  uuid not null references public.mb_therapists(id) on delete cascade,
  joined_at     timestamptz not null default now(),
  primary key (campaign_id, therapist_id)
);
create table if not exists public.mb_promos (
  id            bigserial primary key,
  therapist_id  uuid not null references public.mb_therapists(id) on delete cascade,
  title         text not null default '',
  pct           numeric(5,2) not null check (pct > 0 and pct <= 90),
  code          text not null default '',          -- '' = automatic (no code needed)
  service_ids   bigint[] not null default '{}',     -- empty = all services
  starts_at     timestamptz not null default now(),
  ends_at       timestamptz,
  new_only      boolean not null default false,
  active        boolean not null default true,
  created_at    timestamptz not null default now()
);
create index if not exists mb_promos_therapist on public.mb_promos (therapist_id);

alter table public.mb_vouchers enable row level security;
alter table public.mb_campaigns enable row level security;
alter table public.mb_campaign_members enable row level security;
alter table public.mb_promos enable row level security;
revoke all on public.mb_vouchers, public.mb_campaigns, public.mb_campaign_members, public.mb_promos from public, anon, authenticated;

alter table public.mb_bookings add column if not exists list_price numeric(10,2);
alter table public.mb_bookings add column if not exists discount numeric(10,2) not null default 0;
alter table public.mb_bookings add column if not exists discount_therapist numeric(10,2) not null default 0;
alter table public.mb_bookings add column if not exists discount_mira numeric(10,2) not null default 0;
alter table public.mb_bookings add column if not exists voucher_id bigint references public.mb_vouchers(id) on delete set null;
alter table public.mb_bookings add column if not exists campaign_id bigint references public.mb_campaigns(id) on delete set null;
alter table public.mb_bookings add column if not exists promo_id bigint references public.mb_promos(id) on delete set null;
alter table public.mb_bookings add column if not exists discount_label text not null default '';

insert into public.mb_settings (key, value) values ('promo_max_pct', '30') on conflict (key) do nothing;

-- 2. Helpers --------------------------------------------------------------------
-- a booking that counts (not cancelled / declined / expired)
create or replace function public.mb_booking_counts(b public.mb_bookings)
returns boolean language sql stable security definer set search_path = public as $$
  select b.status = 'completed' or mb_booking_active(b.status, b.created_at);
$$;

-- has this customer (or someone with the same verified phone) booked before?
create or replace function public.mb_is_new_customer(p_user uuid, p_skip bigint default null)
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (select 1 from mb_bookings b where b.customer_id = p_user and b.id is distinct from p_skip and mb_booking_counts(b))
     and not exists (select 1 from mb_bookings b join mb_profiles p on p.id = b.customer_id
                     join mb_profiles me on me.id = p_user
                     where me.phone <> '' and p.phone = me.phone and p.id <> p_user and b.status = 'completed');
$$;

-- the price for a customer: campaign or promo (bigger), then voucher.
-- Returns list_price, discount parts, final price, labels and why a code didn't work.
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

-- 3. Applied automatically when a booking is created (any app version) ----------
--    the code typed at booking is passed in mb.promo_code by mb_create_booking_v3
create or replace function public.mb_bookings_discount()
returns trigger language plpgsql security definer set search_path = public as $$
declare q jsonb; v_pct int := mb_setting_int('commission_pct', 20); v_comm numeric; v_code text := coalesce(current_setting('mb.promo_code', true), '');
begin
  q := mb_price_calc(new.customer_id, new.service_id, v_code, null);
  if q is null then return new; end if;
  if v_code <> '' and (q->>'code_error') <> '' then raise exception '%', q->>'code_error'; end if;
  if (q->>'discount')::numeric <= 0 then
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
drop trigger if exists mb_bookings_discount on public.mb_bookings;
create trigger mb_bookings_discount before insert on public.mb_bookings
  for each row execute function public.mb_bookings_discount();

-- booking with a code; returns the same as v2 with the final price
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
  return r || jsonb_build_object('price', b.price, 'list_price', b.list_price, 'discount', b.discount,
                                 'deposit_amount', b.deposit_amount, 'discount_label', b.discount_label);
end $$;

-- price preview for the booking page
create or replace function public.mb_quote(p_service bigint, p_code text default '')
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := auth.uid();
begin
  return mb_price_calc(v_uid, p_service, p_code, null);
end $$;

-- 4. Offers shown in the app (badges, banner, crossed-out prices) ------------------
create or replace function public.mb_offers()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'campaigns', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'description', c.description,
                     'pct', c.pct, 'max_off', c.max_off, 'starts_at', c.starts_at, 'ends_at', c.ends_at,
                     'therapists', (select coalesce(jsonb_agg(m.therapist_id), '[]') from mb_campaign_members m join mb_therapists t on t.id = m.therapist_id and t.status = 'approved' where m.campaign_id = c.id))
                   order by c.ends_at), '[]')
                  from mb_campaigns c where c.active and now() between c.starts_at and c.ends_at),
    'promos', (select coalesce(jsonb_agg(jsonb_build_object('therapist_id', p.therapist_id,
                  'pct', least(p.pct, coalesce(nullif((select value from mb_settings where key='promo_max_pct'),'')::numeric, 30)),
                  'service_ids', p.service_ids, 'new_only', p.new_only, 'ends_at', p.ends_at)), '[]')
               from mb_promos p join mb_therapists t on t.id = p.therapist_id and t.status = 'approved'
               where p.active and p.code = '' and now() >= p.starts_at and (p.ends_at is null or now() < p.ends_at)));
$$;

-- 5. Admin: vouchers ---------------------------------------------------------------
create or replace function public.mb_admin_promos()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return jsonb_build_object(
    'promo_max_pct', coalesce(nullif((select value from mb_settings where key='promo_max_pct'),'')::numeric, 30),
    'vouchers', (select coalesce(jsonb_agg(jsonb_build_object('id', v.id, 'code', v.code, 'title', v.title, 'kind', v.kind, 'value', v.value,
        'max_off', v.max_off, 'min_price', v.min_price, 'starts_at', v.starts_at, 'ends_at', v.ends_at, 'max_uses', v.max_uses,
        'per_user', v.per_user, 'new_only', v.new_only, 'active', v.active,
        'used', (select count(*) from mb_bookings b where b.voucher_id = v.id and mb_booking_counts(b)),
        'given', (select coalesce(sum(b.discount_mira),0) from mb_bookings b where b.voucher_id = v.id and b.status = 'completed'))
      order by v.active desc, v.id desc), '[]') from mb_vouchers v),
    'campaigns', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'description', c.description, 'pct', c.pct,
        'max_off', c.max_off, 'therapist_share', c.therapist_share, 'starts_at', c.starts_at, 'ends_at', c.ends_at, 'active', c.active,
        'members', (select count(*) from mb_campaign_members m where m.campaign_id = c.id),
        'bookings', (select count(*) from mb_bookings b where b.campaign_id = c.id and mb_booking_counts(b)),
        'sales', (select coalesce(sum(b.price),0) from mb_bookings b where b.campaign_id = c.id and b.status = 'completed'))
      order by c.ends_at desc), '[]') from mb_campaigns c),
    'promos', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'therapist', t.display_name, 'pct', p.pct, 'code', p.code,
        'ends_at', p.ends_at, 'active', p.active,
        'bookings', (select count(*) from mb_bookings b where b.promo_id = p.id and mb_booking_counts(b)))
      order by p.active desc, p.id desc), '[]')
      from mb_promos p join mb_therapists t on t.id = p.therapist_id where p.active or p.created_at > now() - interval '60 days'));
end $$;

create or replace function public.mb_admin_save_voucher(p_id bigint, p_code text, p_title text, p_kind text, p_value numeric,
  p_max_off numeric, p_min_price numeric, p_starts timestamptz, p_ends timestamptz, p_max_uses int, p_per_user int,
  p_new_only boolean, p_active boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_code text := upper(regexp_replace(coalesce(p_code,''), '\s', '', 'g'));
begin
  perform mb_require_admin();
  if v_code !~ '^[A-Z0-9_-]{3,20}$' then raise exception 'Code: 3 to 20 letters/numbers, no spaces.'; end if;
  if p_kind not in ('amount','pct') then raise exception 'Choose ₱ off or %% off.'; end if;
  if coalesce(p_value,0) <= 0 then raise exception 'Enter the discount.'; end if;
  if p_kind = 'pct' and p_value > 90 then raise exception 'Max 90%% off.'; end if;
  if exists (select 1 from mb_vouchers where upper(code) = v_code and id is distinct from p_id)
     or exists (select 1 from mb_promos where upper(code) = v_code) then raise exception 'This code is already used.'; end if;
  if p_id is null then
    insert into mb_vouchers (code, title, kind, value, max_off, min_price, starts_at, ends_at, max_uses, per_user, new_only, active)
    values (v_code, left(coalesce(p_title,''),60), p_kind, p_value, nullif(p_max_off,0), coalesce(p_min_price,0), p_starts, p_ends,
            nullif(p_max_uses,0), greatest(1, coalesce(p_per_user,1)), coalesce(p_new_only,false), coalesce(p_active,true));
  else
    update mb_vouchers set code = v_code, title = left(coalesce(p_title,''),60), kind = p_kind, value = p_value, max_off = nullif(p_max_off,0),
      min_price = coalesce(p_min_price,0), starts_at = p_starts, ends_at = p_ends, max_uses = nullif(p_max_uses,0),
      per_user = greatest(1, coalesce(p_per_user,1)), new_only = coalesce(p_new_only,false), active = coalesce(p_active,true)
    where id = p_id;
  end if;
  return mb_admin_promos();
end $$;

-- 6. Admin: campaigns ----------------------------------------------------------------
create or replace function public.mb_admin_save_campaign(p_id bigint, p_name text, p_description text, p_pct numeric, p_max_off numeric,
  p_therapist_share numeric, p_starts timestamptz, p_ends timestamptz, p_active boolean, p_notify boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_id bigint;
begin
  perform mb_require_admin();
  if length(trim(coalesce(p_name,''))) < 3 then raise exception 'Please enter the campaign name.'; end if;
  if coalesce(p_pct,0) <= 0 or p_pct > 90 then raise exception 'Discount must be 1 to 90%%.'; end if;
  if coalesce(p_therapist_share,-1) < 0 or p_therapist_share > 100 then raise exception 'Therapist share must be 0 to 100%%.'; end if;
  if p_starts is null or p_ends is null or p_ends <= p_starts then raise exception 'Please check the start and end dates.'; end if;
  if p_id is null then
    insert into mb_campaigns (name, description, pct, max_off, therapist_share, starts_at, ends_at, active)
    values (left(trim(p_name),60), left(coalesce(p_description,''),300), p_pct, nullif(p_max_off,0), p_therapist_share, p_starts, p_ends, coalesce(p_active,true))
    returning id into v_id;
  else
    update mb_campaigns set name = left(trim(p_name),60), description = left(coalesce(p_description,''),300), pct = p_pct,
      max_off = nullif(p_max_off,0), therapist_share = p_therapist_share, starts_at = p_starts, ends_at = p_ends, active = coalesce(p_active,true)
    where id = p_id returning id into v_id;
  end if;
  if coalesce(p_notify,false) then   -- invite all approved therapists
    perform mb_notify(t.id, '🔥 Join "' || left(trim(p_name),60) || '"',
      'Give ' || p_pct::numeric(5,0) || '% off and get featured at the top. Open Services > Promos to join.', 'therapist.html#promos')
    from mb_therapists t where t.status = 'approved'
      and not exists (select 1 from mb_campaign_members m where m.campaign_id = v_id and m.therapist_id = t.id);
  end if;
  return mb_admin_promos();
end $$;

create or replace function public.mb_admin_set_promo_max(p_pct numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  if p_pct is null or p_pct < 1 or p_pct > 90 then raise exception 'Max promo must be 1 to 90%%.'; end if;
  insert into mb_settings (key, value) values ('promo_max_pct', p_pct::text) on conflict (key) do update set value = excluded.value;
  return mb_admin_promos();
end $$;

create or replace function public.mb_admin_stop_promo(p_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_t uuid;
begin
  perform mb_require_admin();
  update mb_promos set active = false where id = p_id returning therapist_id into v_t;
  if v_t is not null then perform mb_notify(v_t, 'Your promo was stopped', 'Mira Wellness stopped one of your promos. Contact support if you have questions.', 'therapist.html#promos'); end if;
  return mb_admin_promos();
end $$;

-- 7. Therapist: campaigns + own promos ---------------------------------------------------
create or replace function public.mb_my_promos()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist();
begin
  return jsonb_build_object(
    'promo_max_pct', coalesce(nullif((select value from mb_settings where key='promo_max_pct'),'')::numeric, 30),
    'commission_pct', mb_setting_int('commission_pct', 20),
    'campaigns', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'description', c.description, 'pct', c.pct,
        'max_off', c.max_off, 'therapist_share', c.therapist_share, 'starts_at', c.starts_at, 'ends_at', c.ends_at,
        'joined', exists (select 1 from mb_campaign_members m where m.campaign_id = c.id and m.therapist_id = v_uid),
        'members', (select count(*) from mb_campaign_members m where m.campaign_id = c.id),
        'my_bookings', (select count(*) from mb_bookings b where b.campaign_id = c.id and b.therapist_id = v_uid and mb_booking_counts(b)))
      order by c.starts_at), '[]') from mb_campaigns c where c.active and c.ends_at > now() - interval '14 days'),
    'promos', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'title', p.title, 'pct', p.pct, 'code', p.code,
        'service_ids', p.service_ids, 'starts_at', p.starts_at, 'ends_at', p.ends_at, 'new_only', p.new_only, 'active', p.active,
        'bookings', (select count(*) from mb_bookings b where b.promo_id = p.id and mb_booking_counts(b)))
      order by p.active desc, p.id desc), '[]') from mb_promos p where p.therapist_id = v_uid));
end $$;

create or replace function public.mb_join_campaign(p_id bigint, p_join boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); c mb_campaigns;
begin
  if (select status from mb_therapists where id = v_uid) <> 'approved' then raise exception 'Only approved therapists can join campaigns.'; end if;
  select * into c from mb_campaigns where id = p_id and active and ends_at > now();
  if not found then raise exception 'This campaign has ended.'; end if;
  if p_join then
    insert into mb_campaign_members (campaign_id, therapist_id) values (p_id, v_uid) on conflict do nothing;
  else
    if now() >= c.starts_at and exists (select 1 from mb_bookings b where b.campaign_id = p_id and b.therapist_id = v_uid and mb_booking_active(b.status, b.created_at)) then
      raise exception 'You have open bookings from this campaign. You can leave after they are done.';
    end if;
    delete from mb_campaign_members where campaign_id = p_id and therapist_id = v_uid;
  end if;
  return mb_my_promos();
end $$;

create or replace function public.mb_save_promo(p_id bigint, p_title text, p_pct numeric, p_code text, p_service_ids bigint[],
  p_starts timestamptz, p_ends timestamptz, p_new_only boolean, p_active boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); v_code text := upper(regexp_replace(coalesce(p_code,''), '\s', '', 'g'));
        v_max numeric := coalesce(nullif((select value from mb_settings where key='promo_max_pct'),'')::numeric, 30);
begin
  if (select status from mb_therapists where id = v_uid) <> 'approved' then raise exception 'Only approved therapists can make promos.'; end if;
  if coalesce(p_pct,0) < 1 or p_pct > v_max then raise exception '%', 'Promo must be 1 to ' || v_max::numeric(5,0) || '% off.'; end if;
  if v_code <> '' and v_code !~ '^[A-Z0-9_-]{3,20}$' then raise exception 'Code: 3 to 20 letters/numbers, no spaces.'; end if;
  if v_code <> '' and (exists (select 1 from mb_vouchers where upper(code) = v_code)
       or exists (select 1 from mb_promos where upper(code) = v_code and id is distinct from p_id)) then
    raise exception 'This code is already used. Try another one.';
  end if;
  if p_ends is not null and p_ends <= coalesce(p_starts, now()) then raise exception 'The end date must be after the start.'; end if;
  if exists (select 1 from unnest(coalesce(p_service_ids,'{}')) x where not exists (select 1 from mb_services s where s.id = x and s.therapist_id = v_uid)) then
    raise exception 'Unknown service.';
  end if;
  if p_id is null then
    if (select count(*) from mb_promos where therapist_id = v_uid and active) >= 5 then raise exception 'You can have up to 5 active promos.'; end if;
    insert into mb_promos (therapist_id, title, pct, code, service_ids, starts_at, ends_at, new_only, active)
    values (v_uid, left(coalesce(p_title,''),60), p_pct, v_code, coalesce(p_service_ids,'{}'), coalesce(p_starts, now()), p_ends, coalesce(p_new_only,false), coalesce(p_active,true));
  else
    update mb_promos set title = left(coalesce(p_title,''),60), pct = p_pct, code = v_code, service_ids = coalesce(p_service_ids,'{}'),
      starts_at = coalesce(p_starts, starts_at), ends_at = p_ends, new_only = coalesce(p_new_only,false), active = coalesce(p_active,true)
    where id = p_id and therapist_id = v_uid;
  end if;
  return mb_my_promos();
end $$;

create or replace function public.mb_delete_promo(p_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist();
begin
  if exists (select 1 from mb_bookings where promo_id = p_id) then
    update mb_promos set active = false where id = p_id and therapist_id = v_uid;   -- keep history
  else
    delete from mb_promos where id = p_id and therapist_id = v_uid;
  end if;
  return mb_my_promos();
end $$;

-- 8. Permissions ------------------------------------------------------------------------
revoke all on function public.mb_booking_counts(public.mb_bookings) from public, anon, authenticated;
revoke all on function public.mb_is_new_customer(uuid, bigint) from public, anon, authenticated;
revoke all on function public.mb_price_calc(uuid, bigint, text, bigint) from public, anon, authenticated;
revoke all on function public.mb_bookings_discount() from public, anon, authenticated;
revoke all on function public.mb_create_booking_v3(bigint, timestamptz, text, text, text, text, text, text) from public, anon;
grant execute on function public.mb_create_booking_v3(bigint, timestamptz, text, text, text, text, text, text) to authenticated;
grant execute on function public.mb_quote(bigint, text) to anon, authenticated;
grant execute on function public.mb_offers() to anon, authenticated;
revoke all on function public.mb_admin_promos() from public, anon;
grant execute on function public.mb_admin_promos() to authenticated;
revoke all on function public.mb_admin_save_voucher(bigint, text, text, text, numeric, numeric, numeric, timestamptz, timestamptz, int, int, boolean, boolean) from public, anon;
grant execute on function public.mb_admin_save_voucher(bigint, text, text, text, numeric, numeric, numeric, timestamptz, timestamptz, int, int, boolean, boolean) to authenticated;
revoke all on function public.mb_admin_save_campaign(bigint, text, text, numeric, numeric, numeric, timestamptz, timestamptz, boolean, boolean) from public, anon;
grant execute on function public.mb_admin_save_campaign(bigint, text, text, numeric, numeric, numeric, timestamptz, timestamptz, boolean, boolean) to authenticated;
revoke all on function public.mb_admin_set_promo_max(numeric) from public, anon;
grant execute on function public.mb_admin_set_promo_max(numeric) to authenticated;
revoke all on function public.mb_admin_stop_promo(bigint) from public, anon;
grant execute on function public.mb_admin_stop_promo(bigint) to authenticated;
revoke all on function public.mb_my_promos() from public, anon;
grant execute on function public.mb_my_promos() to authenticated;
revoke all on function public.mb_join_campaign(bigint, boolean) from public, anon;
grant execute on function public.mb_join_campaign(bigint, boolean) to authenticated;
revoke all on function public.mb_save_promo(bigint, text, numeric, text, bigint[], timestamptz, timestamptz, boolean, boolean) from public, anon;
grant execute on function public.mb_save_promo(bigint, text, numeric, text, bigint[], timestamptz, timestamptz, boolean, boolean) to authenticated;
revoke all on function public.mb_delete_promo(bigint) from public, anon;
grant execute on function public.mb_delete_promo(bigint) to authenticated;

select case when exists (select 1 from pg_trigger where tgname = 'mb_bookings_discount')
             and exists (select 1 from pg_proc where proname = 'mb_create_booking_v3')
             and exists (select 1 from pg_proc where proname = 'mb_offers') then 1 else 0 end as ok;
