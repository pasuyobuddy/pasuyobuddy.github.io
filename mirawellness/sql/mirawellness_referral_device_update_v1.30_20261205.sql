-- =====================================================================
-- Mira Wellness - therapist referral codes + one phone at a time v1.30 (2026-12-05)
--  1. Every approved therapist gets a referral code. A new therapist types it when applying.
--     When the new therapist completes their first booking(s), the referrer gets free wallet credit
--     (amount, bookings needed, expiry and monthly limit are Admin settings).
--  2. Therapists can be logged in on one phone at a time: logging in on a new phone logs out the old one.
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- =====================================================================

alter table public.mb_therapists add column if not exists referral_code text;
create unique index if not exists mb_therapists_referral_code_uq on public.mb_therapists (referral_code) where referral_code is not null;

create table if not exists public.mb_referrals (
  id          bigserial primary key,
  referrer_id uuid not null references public.mb_therapists(id) on delete cascade,
  referred_id uuid not null unique references public.mb_therapists(id) on delete cascade,
  status      text not null default 'waiting' check (status in ('waiting','rewarded','capped','cancelled')),
  amount      numeric(12,2) not null default 0,
  created_at  timestamptz not null default now(),
  rewarded_at timestamptz
);
alter table public.mb_referrals enable row level security;

alter table public.mb_wallet_tx drop constraint if exists mb_wallet_tx_kind_check;
alter table public.mb_wallet_tx add constraint mb_wallet_tx_kind_check check (kind in ('opening','welcome','topup','commission','earning','fee_share',
  'withdraw','withdraw_back','free_expired','adjust','penalty','referral'));

insert into public.mb_settings (key, value) values
  ('referral_on', '1'), ('referral_reward', '150'), ('referral_bookings', '1'), ('referral_days', '30'), ('referral_monthly_max', '10'), ('single_device', '1')
on conflict (key) do nothing;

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
  elsif p_key in ('unpaid_pause_1_min','unpaid_pause_2_min','unpaid_pause_3_min') then
    if v !~ '^\d+$' or v::int < 1 or v::int > 10080 then raise exception 'Minutes: 1 to 10080 (7 days).'; end if;
  elsif p_key in ('unpaid_pause_reset_days') then
    if v !~ '^\d+$' or v::int < 1 or v::int > 365 then raise exception 'Days: 1 to 365.'; end if;
  elsif p_key = 'noshow_pause_days' then
    if v !~ '^\d+$' or v::int < 1 or v::int > 90 then raise exception 'Days: 1 to 90.'; end if;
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
  elsif p_key = 'referral_reward' then
    if v !~ '^\d+$' or v::int > 5000 then raise exception 'Referral reward: 0 to 5000.'; end if;
  elsif p_key = 'referral_bookings' then
    if v !~ '^\d+$' or v::int < 1 or v::int > 20 then raise exception 'Completed bookings: 1 to 20.'; end if;
  elsif p_key = 'referral_days' then
    if v !~ '^\d+$' or v::int < 1 or v::int > 365 then raise exception 'Days: 1 to 365.'; end if;
  elsif p_key = 'referral_monthly_max' then
    if v !~ '^\d+$' or v::int < 1 or v::int > 200 then raise exception 'Rewards a month: 1 to 200.'; end if;
  elsif p_key in ('referral_on','single_device') then
    if v not in ('0','1') then raise exception 'Use 1 (on) or 0 (off).'; end if;
  else raise exception 'Unknown setting.'; end if;
  insert into mb_settings (key, value) values (p_key, v) on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('ok', true);
end $$;

-- pay one referral reward (free credit, expires like the welcome credit)
create or replace function public.mb_referral_pay(p_id bigint, p_force boolean default false)
returns boolean language plpgsql security definer set search_path = public as $$
declare r mb_referrals; v_amt numeric := mb_setting_int('referral_reward', 150); v_cnt int; v_name text;
begin
  select * into r from mb_referrals where id = p_id for update;
  if not found or r.status in ('rewarded','cancelled') then return false; end if;
  if v_amt <= 0 then return false; end if;
  if not p_force then
    select count(*) into v_cnt from mb_referrals where referrer_id = r.referrer_id and status = 'rewarded'
      and date_trunc('month', rewarded_at at time zone 'Asia/Manila') = date_trunc('month', now() at time zone 'Asia/Manila');
    if v_cnt >= mb_setting_int('referral_monthly_max', 10) then
      if r.status <> 'capped' then
        update mb_referrals set status = 'capped' where id = r.id;
        perform mb_notify(a.user_id, 'Referral reward waiting', 'A therapist reached this month''s referral limit. Open Therapists > Referrals to reward it by hand if it is fine.', 'admin.html#therapists') from mb_admins a;
      end if;
      return false;
    end if;
  end if;
  select display_name into v_name from mb_therapists where id = r.referred_id;
  if not mb_wallet_move(r.referrer_id, 'referral', 0, v_amt, null, r.id, 'Referral · ' || coalesce(v_name, 'new therapist')) then return false; end if;
  update mb_wallets set free_expires_at = greatest(coalesce(case when free_expires_at > now() then free_expires_at end, now()),
                                                   now() + make_interval(days => greatest(1, mb_setting_int('referral_days', 30))))
   where therapist_id = r.referrer_id;
  update mb_referrals set status = 'rewarded', amount = v_amt, rewarded_at = now() where id = r.id;
  perform mb_notify(r.referrer_id, 'Referral reward: ₱' || to_char(v_amt, 'FM999,999') || ' 🎉',
    coalesce(v_name, 'Your referral') || ' completed a booking. We added ₱' || to_char(v_amt, 'FM999,999') ||
    ' free credit to your wallet (use it within ' || mb_setting_int('referral_days', 30) || ' days).', 'therapist.html#earnings');
  return true;
end $$;

create or replace function public.mb_referral_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare r record;
begin
  if new.status = 'completed' and old.status is distinct from 'completed' and mb_setting_int('referral_on', 1) = 1 then
    begin
      for r in select id from mb_referrals where referred_id = new.therapist_id and status = 'waiting' loop
        if (select count(*) from mb_bookings where therapist_id = new.therapist_id and status = 'completed') >= mb_setting_int('referral_bookings', 1) then
          perform mb_referral_pay(r.id, false);
        end if;
      end loop;
    exception when others then null;   -- a referral problem must never block a booking
    end;
  end if;
  return new;
end $$;
drop trigger if exists mb_bookings_referral on public.mb_bookings;
create trigger mb_bookings_referral after update on public.mb_bookings for each row execute function public.mb_referral_check();

-- my code + my referrals
create or replace function public.mb_my_referral()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); v_code text; v_try int := 0;
begin
  select referral_code into v_code from mb_therapists where id = v_uid;
  while v_code is null and v_try < 20 loop
    v_try := v_try + 1;
    v_code := (select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + floor(random() * 32)::int, 1), '') from generate_series(1, 6));
    begin update mb_therapists set referral_code = v_code where id = v_uid;
    exception when unique_violation then v_code := null; end;
  end loop;
  return jsonb_build_object(
    'code', v_code, 'on', mb_setting_int('referral_on', 1) = 1, 'reward', mb_setting_int('referral_reward', 150),
    'bookings', mb_setting_int('referral_bookings', 1), 'days', mb_setting_int('referral_days', 30),
    'can_enter', mb_setting_int('referral_on', 1) = 1 and not exists (select 1 from mb_referrals where referred_id = v_uid)
                 and not exists (select 1 from mb_bookings where therapist_id = v_uid and status = 'completed'),
    'earned', (select coalesce(sum(amount), 0) from mb_referrals where referrer_id = v_uid and status = 'rewarded'),
    'list', (select coalesce(jsonb_agg(jsonb_build_object('name', t.display_name, 'status', case when r.status = 'capped' then 'waiting' else r.status end,
                'amount', r.amount, 'created_at', r.created_at) order by r.id desc), '[]')
             from mb_referrals r join mb_therapists t on t.id = r.referred_id where r.referrer_id = v_uid));
end $$;

-- a new therapist types a referral code
create or replace function public.mb_use_referral(p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); v_code text := upper(regexp_replace(coalesce(p_code, ''), '\s', '', 'g')); v_ref mb_therapists;
begin
  if not exists (select 1 from mb_therapists where id = v_uid) then raise exception 'Please send your application first, then add the code.'; end if;
  if mb_setting_int('referral_on', 1) <> 1 then raise exception 'Referral codes are not active right now.'; end if;
  if v_code = '' then raise exception 'Please type the referral code.'; end if;
  select * into v_ref from mb_therapists where referral_code = v_code and status = 'approved';
  if not found then raise exception 'That referral code was not found.'; end if;
  if v_ref.id = v_uid then raise exception 'You cannot use your own code.'; end if;
  if exists (select 1 from mb_referrals where referred_id = v_uid) then raise exception 'You already added a referral code.'; end if;
  if exists (select 1 from mb_bookings where therapist_id = v_uid and status = 'completed') then raise exception 'A code can only be added before your first completed booking.'; end if;
  insert into mb_referrals (referrer_id, referred_id) values (v_ref.id, v_uid);
  perform mb_notify(v_ref.id, 'Your referral code was used 🤝',
    coalesce((select display_name from mb_therapists where id = v_uid), 'A new therapist') || ' joined with your code. You earn ₱' || mb_setting_int('referral_reward', 150) ||
    ' free credit after their first completed booking.', 'therapist.html#profile');
  return jsonb_build_object('ok', true, 'referrer', v_ref.display_name);
end $$;

-- admin: list + actions
create or replace function public.mb_admin_referrals()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'status', r.status, 'amount', r.amount, 'created_at', r.created_at, 'rewarded_at', r.rewarded_at,
      'referrer', a.display_name, 'referred', b.display_name,
      'done', (select count(*) from mb_bookings k where k.therapist_id = r.referred_id and k.status = 'completed')) order by r.id desc), '[]')
    from (select * from mb_referrals order by id desc limit 100) r
    join mb_therapists a on a.id = r.referrer_id join mb_therapists b on b.id = r.referred_id);
end $$;

create or replace function public.mb_admin_referral_action(p_id bigint, p_action text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  if p_action = 'cancel' then
    update mb_referrals set status = 'cancelled' where id = p_id and status in ('waiting','capped');
  elsif p_action = 'reward' then
    if not mb_referral_pay(p_id, true) then raise exception 'Nothing to reward (already paid, cancelled, or reward is 0).'; end if;
  else raise exception 'Unknown action.'; end if;
  return mb_admin_referrals();
end $$;

-- ---- one phone at a time (therapists) ----
create table if not exists public.mb_active_device (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  device_id  text not null,
  updated_at timestamptz not null default now()
);
alter table public.mb_active_device enable row level security;

-- 'ok' = this phone is the active one, 'none' = nobody claimed yet, 'other' = another phone logged in later
create or replace function public.mb_device_check(p_device text)
returns text language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); d text;
begin
  if mb_setting_int('single_device', 1) <> 1 or not exists (select 1 from mb_therapists where id = v_uid) then return 'ok'; end if;
  select device_id into d from mb_active_device where user_id = v_uid;
  if d is null then return 'none'; end if;
  return case when d = left(coalesce(p_device, ''), 80) then 'ok' else 'other' end;
end $$;

create or replace function public.mb_device_claim(p_device text)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login();
begin
  if length(coalesce(p_device, '')) < 8 then raise exception 'Bad device.'; end if;
  insert into mb_active_device (user_id, device_id) values (v_uid, left(p_device, 80))
  on conflict (user_id) do update set device_id = excluded.device_id, updated_at = now();
  return true;
end $$;

revoke all on function public.mb_referral_pay(bigint, boolean) from public, anon, authenticated;
revoke all on function public.mb_referral_check() from public, anon, authenticated;
revoke all on function public.mb_my_referral() from public, anon;
revoke all on function public.mb_use_referral(text) from public, anon;
revoke all on function public.mb_admin_referrals() from public, anon;
revoke all on function public.mb_admin_referral_action(bigint, text) from public, anon;
revoke all on function public.mb_device_check(text) from public, anon;
revoke all on function public.mb_device_claim(text) from public, anon;
grant execute on function public.mb_my_referral() to authenticated;
grant execute on function public.mb_use_referral(text) to authenticated;
grant execute on function public.mb_admin_referrals() to authenticated;
grant execute on function public.mb_admin_referral_action(bigint, text) to authenticated;
grant execute on function public.mb_device_check(text) to authenticated;
grant execute on function public.mb_device_claim(text) to authenticated;

select case when to_regclass('public.mb_referrals') is not null and to_regclass('public.mb_active_device') is not null
             and exists (select 1 from pg_proc where proname = 'mb_use_referral') and exists (select 1 from pg_proc where proname = 'mb_device_check') then 1 else 0 end as ok;
