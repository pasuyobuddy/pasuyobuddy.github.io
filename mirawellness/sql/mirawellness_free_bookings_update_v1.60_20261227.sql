-- Mira Wellness - first 50 therapists: 5 free bookings, referral = 1 free booking, double account warning v1.60 (2026-12-27)
-- Run in Supabase > SQL Editor, after v1.59. Safe to run more than once.
--  1. The first 50 APPROVED therapists get 5 bookings without commission (instead of the welcome credit).
--     Only completed bookings use one up. A free booking needs nothing in the wallet.
--  2. Referral: the inviter gets 1 free booking (most 5) after the new therapist completed 3 bookings with different customers.
--     If inviter and invited look like the same person, the reward waits for the admin.
--  3. Admin sees "Possible double account": same mobile number, phone, name or birthday. It is only a warning.
--  4. Date of birth of the therapist (private, 18 or older). Needed before approval.
set lock_timeout = '15s';

do $$ begin   -- first run only: later runs keep what the admin changed
  if not exists (select 1 from mb_settings where key = 'founder_places') then
    insert into mb_settings (key, value) values ('referral_bookings', '3') on conflict (key) do update set value = '3';
  end if;
end $$;
insert into mb_settings (key, value) values ('founder_on', '1'), ('founder_places', '50'), ('founder_bookings', '5'),
  ('referral_free', '1'), ('referral_free_max', '5') on conflict (key) do nothing;

alter table public.mb_therapists add column if not exists founder_no int;
alter table public.mb_therapists add column if not exists free_total int not null default 0;
create unique index if not exists mb_therapists_founder_no_uq on public.mb_therapists (founder_no) where founder_no is not null;
alter table public.mb_therapists add column if not exists birth_date date;
alter table public.mb_bookings add column if not exists free_booking boolean not null default false;
alter table public.mb_bookings add column if not exists commission_waived numeric not null default 0;

alter table public.mb_referrals add column if not exists hold_reason text not null default '';

create table if not exists public.mb_device_seen (
  device_id text not null,
  user_id   uuid not null references auth.users(id) on delete cascade,
  seen_at   timestamptz not null default now(),
  primary key (device_id, user_id)
);
alter table public.mb_device_seen enable row level security;
revoke all on public.mb_device_seen from public, anon, authenticated;
insert into mb_device_seen (device_id, user_id) select device_id, user_id from mb_active_device on conflict do nothing;

-- ---- free bookings ----
-- used = completed, held = accepted and still open, left = what the next accept can use
create or replace function public.mb_free_state(p_therapist uuid, p_skip bigint default null)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('total', t.free_total, 'used', x.used, 'held', x.held, 'left', greatest(0, t.free_total - x.used - x.held), 'founder_no', t.founder_no)
  from mb_therapists t, lateral (
    select count(*) filter (where b.status = 'completed') as used,
           count(*) filter (where b.status in ('awaiting_payment','confirmed','on_the_way','in_progress')) as held
    from mb_bookings b where b.therapist_id = t.id and b.free_booking and b.id is distinct from p_skip) x
  where t.id = p_therapist;
$$;

-- when the therapist accepts: no commission if a free booking is left (runs before the wallet check)
create or replace function public.mb_bookings_free()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.status = 'pending' and new.status = 'confirmed' and new.spa_id is null and not new.free_booking and new.commission > 0 then
    perform 1 from mb_therapists where id = new.therapist_id for update;   -- two accepts at once cannot use the same free booking
    if coalesce((mb_free_state(new.therapist_id, new.id)->>'left')::int, 0) > 0 then
      new.free_booking := true;
      new.commission_waived := new.commission;
      new.therapist_earning := new.therapist_earning + new.commission;
      new.commission := 0;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists mb_bookings_free on public.mb_bookings;
create trigger mb_bookings_free before update of status on public.mb_bookings for each row execute function public.mb_bookings_free();

-- a free booking needs nothing in the wallet
create or replace function public.mb_bookings_wallet_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare s jsonb; v_net numeric; v_need numeric; v_min numeric := mb_setting_int('wallet_min_balance', 0);
begin
  if new.free_booking then return new; end if;
  if new.status = 'confirmed' and old.status = 'pending' and new.payment_method = 'cash' then
    v_net := greatest(0, new.commission - greatest(0, coalesce(new.deposit_amount, 0)));
    v_need := case when coalesce(new.deposit_amount, 0) > 0 then v_net else greatest(v_min, v_net) end;
    if v_need > 0 then
      s := mb_wallet_state(new.therapist_id, new.id);
      if (s->>'available')::numeric < v_need then
        raise exception 'Please top up your wallet first. You need ₱% available to accept this cash booking (you have ₱%). Go to Earnings → Top up.',
          to_char(v_need, 'FM999,999'), to_char(greatest(0, (s->>'available')::numeric), 'FM999,999');
      end if;
    end if;
  end if;
  return new;
end $$;

-- tell the therapist when the last free booking is done
create or replace function public.mb_bookings_free_done()
returns trigger language plpgsql security definer set search_path = public as $$
declare f jsonb;
begin
  if new.free_booking and new.status = 'completed' and old.status is distinct from 'completed' then
    begin
      f := mb_free_state(new.therapist_id);
      if (f->>'left')::int = 0 and (f->>'held')::int = 0 then
        perform mb_notify(new.therapist_id, 'Your free bookings are finished 🎉', 'You kept 100% on ' || (f->>'used') || ' bookings. From your next booking, Mira''s ' ||
          mb_setting_int('commission_pct', 20) || '% commission is taken from your wallet. Invite a therapist to get another free booking.', 'therapist.html#earnings');
      end if;
    exception when others then null;   -- a message problem must never block a booking
    end;
  end if;
  return null;
end $$;
drop trigger if exists mb_bookings_free_done on public.mb_bookings;
create trigger mb_bookings_free_done after update of status on public.mb_bookings for each row execute function public.mb_bookings_free_done();

-- approved: one of the first places = free bookings, everybody else = the welcome credit as before
create or replace function public.mb_therapists_welcome()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_no int; v_n int := mb_setting_int('founder_bookings', 5); v_max int := mb_setting_int('founder_places', 50);
begin
  if new.status = 'approved' and old.status is distinct from 'approved' then
    if new.founder_no is not null then return null; end if;   -- approved again: nothing new
    if mb_setting_int('founder_on', 1) = 1 and v_n > 0 and not exists (select 1 from mb_wallet_tx where therapist_id = new.id and kind = 'welcome') then
      perform pg_advisory_xact_lock(hashtext('mb_founder'));
      select g into v_no from generate_series(1, v_max) g where not exists (select 1 from mb_therapists where founder_no = g) order by g limit 1;
      if v_no is not null then
        update mb_therapists set founder_no = v_no, free_total = free_total + v_n where id = new.id;
        perform mb_notify(new.id, 'Your first ' || v_n || ' bookings are free 🎁', 'You are therapist ' || v_no || ' of our first ' || v_max || '. You keep 100% of what the customer pays on your first ' ||
          v_n || ' completed bookings. After that, Mira''s commission is ' || mb_setting_int('commission_pct', 20) || '%.', 'therapist.html#home');
        return null;
      end if;
    end if;
    perform mb_wallet_welcome(new.id);
  end if;
  return null;
end $$;

create or replace function public.mb_my_free()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_require_login();
begin
  return coalesce(mb_free_state(v_uid), '{"total":0,"used":0,"held":0,"left":0}'::jsonb) || jsonb_build_object('pct', mb_setting_int('commission_pct', 20),
    'ids', (select coalesce(jsonb_agg(id), '[]') from mb_bookings where therapist_id = v_uid and free_booking));
end $$;

-- other therapist accounts that look like the same person (a warning, two people can share a phone)
create or replace function public.mb_same_as(p_id uuid)
returns table (id uuid, name text, status text, why text[]) language sql stable security definer set search_path = public as $$
  with p as (
    select t.id, t.display_name, t.status, t.birth_date as bd, right(regexp_replace(coalesce(pr.phone, ''), '\D', '', 'g'), 10) as ph,
           lower(regexp_replace(coalesce(nullif(pr.full_name, ''), t.display_name, ''), '[[:space:].,''-]', '', 'g')) as nm
    from mb_therapists t join mb_profiles pr on pr.id = t.id),
  m as (
    select b.id, b.display_name, b.status, array_remove(array[
        case when a.bd = b.bd then 'same birthday' end,
        case when length(a.ph) = 10 and a.ph = b.ph then 'same mobile number' end,
        case when exists (select 1 from mb_device_seen x join mb_device_seen y on y.device_id = x.device_id where x.user_id = a.id and y.user_id = b.id) then 'same phone' end,
        case when length(a.nm) >= 5 and a.nm = b.nm then 'same name' end], null) as why
    from p a join p b on b.id <> a.id where a.id = p_id)
  select m.id, m.display_name, m.status, m.why from m where cardinality(m.why) > 0;
$$;

-- ---- referrals: 1 free booking ----
create or replace function public.mb_referral_pay(p_id bigint, p_force boolean default false)
returns boolean language plpgsql security definer set search_path = public as $$
declare r mb_referrals; v_amt numeric := mb_setting_int('referral_reward', 150); v_cnt int; v_name text; v_free int := mb_setting_int('referral_free', 1); v_why text;
begin
  select * into r from mb_referrals where id = p_id for update;
  if not found or r.status in ('rewarded','cancelled') then return false; end if;
  if v_free <= 0 and v_amt <= 0 then return false; end if;
  perform 1 from mb_therapists where id = r.referrer_id for update;
  if not p_force then
    -- somebody may invite himself with a second account: then the admin decides
    select array_to_string(x.why, ', ') into v_why from mb_same_as(r.referrer_id) x where x.id = r.referred_id;
    if v_why is not null then
      update mb_referrals set status = 'capped', hold_reason = v_why where id = r.id;
      perform mb_notify(a.user_id, 'Check a referral 🔎', 'The inviter and the new therapist may be the same person (' || v_why || '). Open Therapists > Referrals, compare the ID and selfie, then reward or cancel.', 'admin.html#therapists') from mb_admins a;
      return false;
    end if;
    if v_free > 0 then
      select count(*) into v_cnt from mb_referrals where referrer_id = r.referrer_id and status = 'rewarded' and amount = 0;
    else
      select count(*) into v_cnt from mb_referrals where referrer_id = r.referrer_id and status = 'rewarded'
        and date_trunc('month', rewarded_at at time zone 'Asia/Manila') = date_trunc('month', now() at time zone 'Asia/Manila');
    end if;
    if v_cnt >= (case when v_free > 0 then mb_setting_int('referral_free_max', 5) else mb_setting_int('referral_monthly_max', 10) end) then
      if r.status <> 'capped' then
        update mb_referrals set status = 'capped' where id = r.id;
        perform mb_notify(a.user_id, 'Referral reward waiting', 'A therapist reached the referral limit. Open Therapists > Referrals to reward it by hand if it is fine.', 'admin.html#therapists') from mb_admins a;
      end if;
      return false;
    end if;
  end if;
  select display_name into v_name from mb_therapists where id = r.referred_id;
  if v_free > 0 then
    update mb_therapists set free_total = free_total + v_free where id = r.referrer_id;
    update mb_referrals set status = 'rewarded', amount = 0, rewarded_at = now() where id = r.id;
    perform mb_notify(r.referrer_id, 'You got ' || v_free || ' free booking' || case when v_free > 1 then 's' else '' end || ' 🎁',
      'Thank you for inviting ' || coalesce(v_name, 'a therapist') || '. You keep 100% on it: no commission.', 'therapist.html#home');
    return true;
  end if;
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

-- different real customers served: not the inviter, and not a booking with the inviter's or the therapist's own number
create or replace function public.mb_referral_done(p_referred uuid, p_referrer uuid)
returns int language sql stable security definer set search_path = public as $$
  select count(distinct b.customer_id)::int from mb_bookings b left join mb_profiles c on c.id = b.customer_id
  where b.therapist_id = p_referred and b.status = 'completed' and b.customer_id is distinct from p_referrer
    and not exists (select 1 from mb_profiles t where t.id in (p_referred, p_referrer) and length(regexp_replace(coalesce(t.phone, ''), '\D', '', 'g')) >= 10
      and right(regexp_replace(t.phone, '\D', '', 'g'), 10) in (right(regexp_replace(coalesce(b.contact_phone, ''), '\D', '', 'g'), 10), right(regexp_replace(coalesce(c.phone, ''), '\D', '', 'g'), 10)));
$$;

create or replace function public.mb_admin_referrals()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'status', r.status, 'amount', r.amount, 'created_at', r.created_at, 'rewarded_at', r.rewarded_at,
      'referrer', a.display_name, 'referred', b.display_name, 'hold_reason', r.hold_reason,
      'same', (select array_to_string(x.why, ', ') from mb_same_as(r.referrer_id) x where x.id = r.referred_id),
      'done', mb_referral_done(r.referred_id, r.referrer_id)) order by r.id desc), '[]')
    from (select * from mb_referrals order by id desc limit 100) r
    join mb_therapists a on a.id = r.referrer_id join mb_therapists b on b.id = r.referred_id);
end $$;

-- a referral counts different customers, so one friend booking many times does not earn the reward
create or replace function public.mb_referral_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare r record;
begin
  if new.status = 'completed' and old.status is distinct from 'completed' and mb_setting_int('referral_on', 1) = 1 then
    begin
      for r in select id, referrer_id from mb_referrals where referred_id = new.therapist_id and status = 'waiting' loop
        if mb_referral_done(new.therapist_id, r.referrer_id) >= mb_setting_int('referral_bookings', 3) then
          perform mb_referral_pay(r.id, false);
        end if;
      end loop;
    exception when others then null;   -- a referral problem must never block a booking
    end;
  end if;
  return new;
end $$;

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
    'free', mb_setting_int('referral_free', 1), 'free_max', mb_setting_int('referral_free_max', 5),
    'bookings', mb_setting_int('referral_bookings', 3), 'days', mb_setting_int('referral_days', 30),
    'can_enter', mb_setting_int('referral_on', 1) = 1 and not exists (select 1 from mb_referrals where referred_id = v_uid)
                 and not exists (select 1 from mb_bookings where therapist_id = v_uid and status = 'completed'),
    'earned', (select coalesce(sum(amount), 0) from mb_referrals where referrer_id = v_uid and status = 'rewarded'),
    'list', (select coalesce(jsonb_agg(jsonb_build_object('name', t.display_name, 'status', case when r.status = 'capped' then 'waiting' else r.status end,
                'amount', r.amount, 'created_at', r.created_at) order by r.id desc), '[]')
             from mb_referrals r join mb_therapists t on t.id = r.referred_id where r.referrer_id = v_uid));
end $$;

create or replace function public.mb_use_referral(p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); v_code text := upper(regexp_replace(coalesce(p_code, ''), '\s', '', 'g')); v_ref mb_therapists; v_n int := mb_setting_int('referral_bookings', 3); v_free int := mb_setting_int('referral_free', 1);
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
    coalesce((select display_name from mb_therapists where id = v_uid), 'A new therapist') || ' joined with your code. You get ' ||
    case when v_free > 0 then v_free || ' free booking' || case when v_free > 1 then 's' else '' end else '₱' || mb_setting_int('referral_reward', 150) || ' free credit' end ||
    ' after they complete bookings with ' || v_n || ' different customer' || case when v_n > 1 then 's' else '' end || '.', 'therapist.html#profile');
  return jsonb_build_object('ok', true, 'referrer', v_ref.display_name);
end $$;

-- ---- date of birth (private: only the therapist and the admin) ----
create or replace function public.mb_my_birthday()
returns date language plpgsql stable security definer set search_path = public as $$
begin
  return (select birth_date from mb_therapists where id = mb_require_login());
end $$;

create or replace function public.mb_save_my_birthday(p_date date)
returns date language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); t mb_therapists;
begin
  select * into t from mb_therapists where id = v_uid;
  if not found then raise exception 'Therapists only.'; end if;
  if p_date is null or p_date < date '1930-01-01' then raise exception 'Please enter your date of birth.'; end if;
  if p_date > ((now() at time zone 'Asia/Manila')::date - interval '18 years')::date then raise exception 'You must be at least 18 years old to join.'; end if;
  if t.status = 'approved' and t.birth_date is not null and t.birth_date <> p_date then raise exception 'We already checked your date of birth with your ID. Please message support to change it.'; end if;
  update mb_therapists set birth_date = p_date where id = v_uid;
  return p_date;
end $$;

create or replace function public.mb_admin_set_therapist_status(p_id uuid, p_status text, p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare t mb_therapists; v_missing text[] := '{}';
begin
  perform mb_require_admin();
  if p_status not in ('pending','approved','suspended') then raise exception 'Unknown status.'; end if;
  select * into t from mb_therapists where id = p_id;
  if not found then raise exception 'Therapist not found.'; end if;
  if p_status = 'approved' then
    if t.id_doc_path = ''          then v_missing := v_missing || 'valid ID'::text; end if;
    if t.selfie_doc_path = ''      then v_missing := v_missing || 'selfie with ID'::text; end if;
    if t.loi_doc_path = ''         then v_missing := v_missing || 'signed Letter of Intent'::text; end if;
    if t.terms_accepted_at is null then v_missing := v_missing || 'Terms & Privacy acceptance'::text; end if;
    if t.birth_date is null        then v_missing := v_missing || 'date of birth (Profile > Personal Information)'::text; end if;
    if array_length(v_missing, 1) > 0 then
      raise exception 'Cannot approve yet. Missing: %.', array_to_string(v_missing, ', ');
    end if;
  end if;
  update mb_therapists set status = p_status, admin_note = left(coalesce(p_note,''),300), updated_at = now() where id = p_id;
  perform mb_notify(p_id,
    case p_status when 'approved' then 'You are approved! 🎉' when 'suspended' then 'Account suspended' else 'Application update' end,
    case p_status when 'approved' then 'Customers can now find and book you. Make sure your services and schedule are set.'
                  else coalesce(nullif(p_note,''), 'Please check the app for details.') end,
    'therapist.html#home');
  return jsonb_build_object('ok', true);
end $$;

-- ---- which phones an account used (for the double account warning) ----
create or replace function public.mb_device_check(p_device text)
returns text language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); d text;
begin
  if not exists (select 1 from mb_therapists where id = v_uid) then return 'ok'; end if;
  if length(coalesce(p_device, '')) >= 8 then insert into mb_device_seen (device_id, user_id) values (left(p_device, 80), v_uid) on conflict do nothing; end if;
  if mb_setting_int('single_device', 1) <> 1 then return 'ok'; end if;
  select device_id into d from mb_active_device where user_id = v_uid;
  if d is null then return 'none'; end if;
  return case when d = left(coalesce(p_device, ''), 80) then 'ok' else 'other' end;
end $$;

-- ---- admin ----
create or replace function public.mb_admin_free_info()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return jsonb_build_object('on', mb_setting_int('founder_on', 1) = 1, 'places', mb_setting_int('founder_places', 50), 'per', mb_setting_int('founder_bookings', 5),
    'taken', (select count(*) from mb_therapists where founder_no is not null),
    'free', (select coalesce(jsonb_object_agg(id, mb_free_state(id)), '{}') from mb_therapists),
    'birth', (select coalesce(jsonb_object_agg(id, jsonb_build_object('date', birth_date, 'age', extract(year from age((now() at time zone 'Asia/Manila')::date, birth_date))::int)), '{}') from mb_therapists where birth_date is not null),
    'dups', (select coalesce(jsonb_object_agg(z.id, z.l), '{}') from (
        select t.id, jsonb_agg(jsonb_build_object('id', x.id, 'name', x.name, 'status', x.status, 'why', to_jsonb(x.why)) order by x.name) as l
        from mb_therapists t cross join lateral mb_same_as(t.id) x group by t.id) z));
end $$;

-- give or take free bookings by hand (p_total = all free bookings this therapist ever gets)
create or replace function public.mb_admin_set_free(p_id uuid, p_total int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare f jsonb; v_old int;
begin
  perform mb_require_admin();
  if p_total is null or p_total < 0 or p_total > 100 then raise exception 'Free bookings: 0 to 100.'; end if;
  select free_total into v_old from mb_therapists where id = p_id for update;
  if not found then raise exception 'Therapist not found.'; end if;
  update mb_therapists set free_total = p_total where id = p_id;
  f := mb_free_state(p_id);
  if p_total > v_old then
    perform mb_notify(p_id, 'Free bookings for you 🎁', 'You have ' || (f->>'left') || ' free bookings: you keep 100%, no commission.', 'therapist.html#home');
  end if;
  return f;
end $$;

create or replace function public.mb_admin_save_offer(p_key text, p_value text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v text := trim(coalesce(p_value, ''));
begin
  perform mb_require_admin();
  if p_key not in ('founder_on','founder_places','founder_bookings','referral_free','referral_free_max') then raise exception 'Unknown setting.'; end if;
  if v !~ '^\d{1,4}$' then raise exception 'Please enter a whole number.'; end if;
  if p_key = 'founder_on' and v::int > 1 then raise exception 'Use 1 (on) or 0 (off).'; end if;
  if p_key = 'founder_places' and v::int > 1000 then raise exception 'Places: 0 to 1000.'; end if;
  if p_key in ('founder_bookings','referral_free','referral_free_max') and v::int > 50 then raise exception 'Please enter 0 to 50.'; end if;
  insert into mb_settings (key, value) values (p_key, v) on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.mb_free_state(uuid, bigint) from public, anon, authenticated;
revoke all on function public.mb_same_as(uuid) from public, anon, authenticated;
revoke all on function public.mb_referral_done(uuid, uuid) from public, anon, authenticated;
revoke all on function public.mb_bookings_free() from public, anon, authenticated;
revoke all on function public.mb_bookings_free_done() from public, anon, authenticated;
revoke all on function public.mb_my_free() from public, anon;
revoke all on function public.mb_my_birthday() from public, anon;
revoke all on function public.mb_save_my_birthday(date) from public, anon;
revoke all on function public.mb_admin_free_info() from public, anon;
revoke all on function public.mb_admin_set_free(uuid, int) from public, anon;
revoke all on function public.mb_admin_save_offer(text, text) from public, anon;
grant execute on function public.mb_my_free() to authenticated;
grant execute on function public.mb_my_birthday() to authenticated;
grant execute on function public.mb_save_my_birthday(date) to authenticated;
grant execute on function public.mb_admin_free_info() to authenticated;
grant execute on function public.mb_admin_set_free(uuid, int) to authenticated;
grant execute on function public.mb_admin_save_offer(text, text) to authenticated;

select case when to_regclass('public.mb_device_seen') is not null
             and (select count(*) from pg_proc where proname in ('mb_free_state','mb_my_free','mb_admin_free_info','mb_admin_set_free','mb_admin_save_offer','mb_same_as','mb_referral_done','mb_my_birthday','mb_save_my_birthday')) = 9
             and (select count(*) from pg_trigger where tgname in ('mb_bookings_free','mb_bookings_free_done')) = 2 then 1 else 0 end as ok;
