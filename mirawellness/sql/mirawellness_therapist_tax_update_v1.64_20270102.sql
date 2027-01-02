-- Mira Wellness v1.64: tax taken from the therapist's pay (OFF until you turn it on in Admin > Settings).
-- Tax = rate x (what the therapist earns after commission, WITHOUT the transportation fee). Needs v1.63. Safe to run more than once.
set lock_timeout = '15s';

-- 1. Settings: off, 8%
insert into public.mb_settings (key, value) values ('tax_on', '0'), ('tax_pct', '8') on conflict (key) do nothing;

create or replace function public.mb_tax_pct()
returns numeric language sql stable security definer set search_path = public as $$
  select case when coalesce((select value from mb_settings where key = 'tax_on'), '0') = '1'
              then coalesce((select nullif(value, '')::numeric from mb_settings where key = 'tax_pct'), 0) else 0 end;
$$;

-- 2. Each booking keeps its own rate, so a later change never touches a booking that was already made
alter table public.mb_bookings add column if not exists tax_rate numeric(5,2) not null default 0;
alter table public.mb_bookings add column if not exists tax_amount numeric(12,2) not null default 0;

create or replace function public.mb_bookings_tax()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then new.tax_rate := mb_tax_pct();
  elsif old.status = 'completed' then return new; end if;
  new.tax_amount := case when new.spa_id is not null then 0   -- the spa pays its own team
    else round(greatest(0, coalesce(new.therapist_earning, 0) - coalesce(new.travel_fee, 0)) * new.tax_rate / 100.0, 2) end;
  return new;
end $$;
drop trigger if exists mb_bookings_ztax on public.mb_bookings;     -- new booking: after the discount, repeat and time charge triggers
create trigger mb_bookings_ztax before insert on public.mb_bookings for each row execute function public.mb_bookings_tax();
drop trigger if exists mb_bookings_tax on public.mb_bookings;      -- accepted: after the free booking trigger, before the wallet check
create trigger mb_bookings_tax before update on public.mb_bookings for each row execute function public.mb_bookings_tax();

-- 3. Wallet: the tax is its own line, taken once when the massage is completed
alter table public.mb_wallet_tx drop constraint if exists mb_wallet_tx_kind_check;
alter table public.mb_wallet_tx add constraint mb_wallet_tx_kind_check check (kind in ('opening','welcome','topup','commission','earning','fee_share',
  'withdraw','withdraw_back','free_expired','adjust','penalty','tax'));

create or replace function public.mb_wallet_move(p_therapist uuid, p_kind text, p_main numeric, p_free numeric,
                                                 p_booking bigint default null, p_ref bigint default null,
                                                 p_note text default '', p_by uuid default null)
returns boolean language plpgsql security definer set search_path = public as $$
declare w mb_wallets;
begin
  insert into mb_wallets (therapist_id) values (p_therapist) on conflict (therapist_id) do nothing;
  perform mb_wallet_expire(p_therapist);
  select * into w from mb_wallets where therapist_id = p_therapist for update;
  -- never do the same thing twice (the wallet row lock makes this check safe)
  if p_booking is not null and p_kind in ('commission','earning','fee_share','tax')
     and exists (select 1 from mb_wallet_tx where booking_id = p_booking and kind = p_kind) then return false; end if;
  if p_ref is not null and p_kind in ('topup','withdraw','withdraw_back')
     and exists (select 1 from mb_wallet_tx where ref_id = p_ref and kind = p_kind) then return false; end if;
  if p_kind = 'welcome' and exists (select 1 from mb_wallet_tx where therapist_id = p_therapist and kind = 'welcome') then return false; end if;

  update mb_wallets set main = main + coalesce(p_main, 0), free = free + coalesce(p_free, 0), updated_at = now()
  where therapist_id = p_therapist returning * into w;
  insert into mb_wallet_tx (therapist_id, kind, main_amount, free_amount, main_after, free_after, booking_id, ref_id, note, created_by)
  values (p_therapist, p_kind, coalesce(p_main, 0), coalesce(p_free, 0), w.main, w.free, p_booking, p_ref, left(coalesce(p_note, ''), 200), p_by);
  return true;
end $$;

create or replace function public.mb_wallet_state(p_therapist uuid, p_skip_booking bigint default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare w mb_wallets; v_res numeric;
begin
  perform mb_wallet_expire(p_therapist);
  select * into w from mb_wallets where therapist_id = p_therapist;
  select coalesce(sum(greatest(0, mb_booking_net_commission(b) + b.tax_amount)), 0) into v_res
  from mb_bookings b where b.therapist_id = p_therapist and b.payment_method = 'cash'
    and b.status in ('confirmed','on_the_way','in_progress') and b.id is distinct from p_skip_booking;
  return jsonb_build_object('main', coalesce(w.main, 0), 'free', coalesce(w.free, 0),
    'free_expires_at', case when coalesce(w.free, 0) > 0 then w.free_expires_at end,
    'total', coalesce(w.main, 0) + coalesce(w.free, 0), 'reserved', v_res,
    'available', coalesce(w.main, 0) + coalesce(w.free, 0) - v_res);
end $$;

create or replace function public.mb_bookings_wallet_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare s jsonb; v_net numeric; v_tax numeric := coalesce(new.tax_amount, 0); v_money numeric; v_need numeric; v_min numeric := mb_setting_int('wallet_min_balance', 0);
begin
  if new.free_booking then return new; end if;
  if new.status = 'confirmed' and old.status = 'pending' and new.payment_method = 'cash' then
    v_net := greatest(0, new.commission - greatest(0, coalesce(new.deposit_amount, 0)));
    v_need := case when coalesce(new.deposit_amount, 0) > 0 then v_net else greatest(v_min, v_net) end;
    v_need := greatest(v_need, v_net + v_tax);
    if v_need > 0 then
      s := mb_wallet_state(new.therapist_id, new.id);
      if (s->>'available')::numeric < v_need then
        raise exception 'Please top up your wallet first. You need ₱% available to accept this cash booking (you have ₱%). Go to Earnings → Top up.',
          to_char(v_need, 'FM999,999'), to_char(greatest(0, (s->>'available')::numeric), 'FM999,999');
      end if;
      -- free credit pays commission only: the tax needs real money
      if v_tax > 0 then
        v_money := (s->>'available')::numeric - greatest(0, (s->>'free')::numeric - v_net - (s->>'reserved')::numeric);
        if v_money < v_net + v_tax then
          raise exception 'Please top up your wallet first. Free credit can only pay the commission, not the tax of ₱%. Go to Earnings → Top up.', to_char(v_tax, 'FM999,990.00');
        end if;
      end if;
    end if;
  end if;
  return new;
end $$;

create or replace function public.mb_bookings_wallet_tax()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'completed' and old.status is distinct from 'completed' and new.tax_amount > 0 and new.spa_id is null
     and (new.payment_method = 'cash' or new.payment_status = 'paid') then
    perform mb_wallet_move(new.therapist_id, 'tax', -new.tax_amount, 0, new.id, null,
      'Tax ' || trim(trailing '.' from trim(trailing '0' from new.tax_rate::text)) || '% · ' || new.type_name || ' #' || new.id);
  end if;
  return null;
end $$;
drop trigger if exists mb_bookings_wallet_tax on public.mb_bookings;
create trigger mb_bookings_wallet_tax after update of status on public.mb_bookings for each row execute function public.mb_bookings_wallet_tax();

-- 4. The therapist sees the tax before accepting, and the total taken
create or replace function public.mb_my_tax()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); v_year date := date_trunc('year', now() at time zone 'Asia/Manila')::date;
begin
  return jsonb_build_object('pct', mb_tax_pct(),
    'rates', (select coalesce(jsonb_object_agg(id, tax_rate), '{}') from mb_bookings where therapist_id = v_uid and tax_rate > 0 and spa_id is null),
    'year', (select coalesce(-sum(main_amount), 0) from mb_wallet_tx where therapist_id = v_uid and kind = 'tax' and (created_at at time zone 'Asia/Manila')::date >= v_year),
    'jobs', (select count(*) from mb_wallet_tx where therapist_id = v_uid and kind = 'tax' and (created_at at time zone 'Asia/Manila')::date >= v_year));
end $$;

-- the earnings page shows the money after tax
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
    'today', (select jsonb_build_object('count', count(*), 'gross', coalesce(sum(case when spa_id is null then price else spa_fee end),0), 'net', coalesce(sum(case when spa_id is null then therapist_earning - tax_amount else spa_fee end),0))
              from mb_bookings where therapist_id = v_uid and status = 'completed' and (start_at at time zone 'Asia/Manila')::date = v_today),
    'week',  (select jsonb_build_object('count', count(*), 'gross', coalesce(sum(case when spa_id is null then price else spa_fee end),0), 'net', coalesce(sum(case when spa_id is null then therapist_earning - tax_amount else spa_fee end),0))
              from mb_bookings where therapist_id = v_uid and status = 'completed' and (start_at at time zone 'Asia/Manila')::date > v_today - 7),
    'month', (select jsonb_build_object('count', count(*), 'gross', coalesce(sum(case when spa_id is null then price else spa_fee end),0), 'net', coalesce(sum(case when spa_id is null then therapist_earning - tax_amount else spa_fee end),0))
              from mb_bookings where therapist_id = v_uid and status = 'completed' and (start_at at time zone 'Asia/Manila')::date > v_today - 30),
    -- kept for older app versions
    'commission_due', (m->>'cash_commission_due')::numeric, 'commission_paid', (m->>'paid_to_platform')::numeric,
    'money', m, 'balance', (m->>'balance')::numeric,
    'commission_pct', mb_setting_int('commission_pct', 20),
    'settlements', (select coalesce(jsonb_agg(jsonb_build_object('amount', amount, 'reference', reference, 'note', note,
                      'direction', direction, 'created_at', created_at) order by created_at desc), '[]')
                    from (select * from mb_settlements where therapist_id = v_uid order by created_at desc limit 30) s));
end $function$;

-- 5. Admin: who was charged how much, and the two settings
create or replace function public.mb_admin_tax(p_from date, p_to date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return (with x as (
      select t.therapist_id, -t.main_amount as tax, greatest(0, b.therapist_earning - coalesce(b.travel_fee, 0)) as base
      from mb_wallet_tx t left join mb_bookings b on b.id = t.booking_id
      where t.kind = 'tax' and (t.created_at at time zone 'Asia/Manila')::date between p_from and p_to),
    g as (select h.display_name as name, count(*) as jobs, coalesce(sum(x.base), 0) as base, sum(x.tax) as tax
          from x join mb_therapists h on h.id = x.therapist_id group by h.id, h.display_name)
    select jsonb_build_object('pct', mb_tax_pct(), 'total', coalesce(sum(tax), 0), 'base', coalesce(sum(base), 0), 'jobs', coalesce(sum(jobs), 0),
      'rows', coalesce(jsonb_agg(jsonb_build_object('name', name, 'jobs', jobs, 'base', base, 'tax', tax) order by tax desc, name), '[]')) from g);
end $$;

create or replace function public.mb_admin_save_tax(p_key text, p_value text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v text := trim(coalesce(p_value, ''));
begin
  perform mb_require_admin();
  if p_key = 'tax_on' then
    if v not in ('0', '1') then raise exception 'Use 1 (on) or 0 (off).'; end if;
  elsif p_key = 'tax_pct' then
    if v !~ '^\d{1,2}(\.\d{1,2})?$' or v::numeric > 20 then raise exception 'Tax rate: 0 to 20, for example 8 or 0.5.'; end if;
  else raise exception 'Unknown setting.'; end if;
  insert into mb_settings (key, value) values (p_key, v) on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('ok', true);
end $$;

-- 6. Who can call what
revoke all on function public.mb_tax_pct(), public.mb_bookings_tax(), public.mb_bookings_wallet_tax(), public.mb_bookings_wallet_check(),
  public.mb_wallet_state(uuid, bigint), public.mb_wallet_move(uuid, text, numeric, numeric, bigint, bigint, text, uuid) from public, anon, authenticated;
revoke all on function public.mb_my_earnings(), public.mb_my_tax(), public.mb_admin_tax(date, date), public.mb_admin_save_tax(text, text) from public, anon;
grant execute on function public.mb_my_earnings(), public.mb_my_tax(), public.mb_admin_tax(date, date), public.mb_admin_save_tax(text, text) to authenticated;

-- Check (should show ok = 1)
select case when (select value from public.mb_settings where key = 'tax_pct') is not null
             and exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'mb_bookings' and column_name = 'tax_amount')
             and (select count(*) from pg_trigger where tgname in ('mb_bookings_ztax', 'mb_bookings_tax', 'mb_bookings_wallet_tax')) = 3
             and has_function_privilege('authenticated', 'public.mb_my_tax()', 'execute')
             and not has_function_privilege('anon', 'public.mb_my_tax()', 'execute')
             and not has_function_privilege('authenticated', 'public.mb_tax_pct()', 'execute')
             and not has_function_privilege('anon', 'public.mb_admin_save_tax(text, text)', 'execute') then 1 else 0 end as ok;
