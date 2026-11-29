-- =====================================================================
-- Massage Buddy - therapist wallet update v1.14 (2026-11-29)
--
-- What it does:
--   * Every therapist gets a WALLET (no more chasing therapists for commission):
--       - Main balance: GCash top-ups + earnings. Can be withdrawn.
--       - Free credit: welcome gift when approved. Only pays commission,
--         cannot be withdrawn, expires (default 30 days).
--   * Top up by GCash (PayMongo) from the therapist app.
--   * Cash booking completed  -> commission taken from the wallet automatically
--                                (free credit first). Deposit already held by
--                                Massage Buddy is subtracted.
--   * GCash booking completed  -> therapist earning added to the wallet.
--   * Cancellation / no-show fee -> therapist's 80% share added to the wallet.
--   * To ACCEPT a cash booking the wallet must have at least the minimum
--     (default ₱200) and enough to cover the commission.
--   * Withdraw (default minimum ₱500): admin sends by GCash and marks it Paid.
--   * Old balances (before the wallet) are moved into the wallet once.
--
-- How to run:
--   Supabase > SQL Editor > New query > paste ALL of this > Run.
--   Run it AFTER v1.13 (payments). Safe to run again. Ends with ok = 1.
-- =====================================================================

set lock_timeout = '15s';

-- 1. Tables -------------------------------------------------------------------
create table if not exists public.mb_wallets (
  therapist_id    uuid primary key references public.mb_therapists(id) on delete cascade,
  main            numeric(12,2) not null default 0,   -- real money (top-ups, earnings): can be withdrawn
  free            numeric(12,2) not null default 0,   -- free credit: only pays commission
  free_expires_at timestamptz,
  updated_at      timestamptz not null default now()
);

create table if not exists public.mb_wallet_tx (
  id           bigserial primary key,
  therapist_id uuid not null references public.mb_therapists(id) on delete cascade,
  kind         text not null check (kind in ('opening','welcome','topup','commission','earning','fee_share',
                                             'withdraw','withdraw_back','free_expired','adjust')),
  main_amount  numeric(12,2) not null default 0,
  free_amount  numeric(12,2) not null default 0,
  main_after   numeric(12,2) not null default 0,
  free_after   numeric(12,2) not null default 0,
  booking_id   bigint references public.mb_bookings(id) on delete set null,
  ref_id       bigint,
  note         text not null default '',
  created_by   uuid,
  created_at   timestamptz not null default now()
);
create index if not exists mb_wallet_tx_therapist on public.mb_wallet_tx (therapist_id, created_at desc);
-- each booking pays commission / earning / fee share only once; each top-up is added only once
create unique index if not exists mb_wallet_tx_booking_once on public.mb_wallet_tx (booking_id, kind)
  where booking_id is not null and kind in ('commission','earning','fee_share');
create unique index if not exists mb_wallet_tx_ref_once on public.mb_wallet_tx (ref_id, kind)
  where ref_id is not null and kind in ('topup','withdraw','withdraw_back');
create unique index if not exists mb_wallet_tx_welcome_once on public.mb_wallet_tx (therapist_id) where kind = 'welcome';

create table if not exists public.mb_topups (
  id                  bigserial primary key,
  therapist_id        uuid not null references public.mb_therapists(id) on delete cascade,
  amount              numeric(10,2) not null check (amount > 0),
  status              text not null default 'pending' check (status in ('pending','paid','expired')),
  paymongo_session_id text not null default '',
  paymongo_payment_id text not null default '',
  created_at          timestamptz not null default now(),
  paid_at             timestamptz
);
create index if not exists mb_topups_therapist on public.mb_topups (therapist_id, created_at desc);

create table if not exists public.mb_withdrawals (
  id           bigserial primary key,
  therapist_id uuid not null references public.mb_therapists(id) on delete cascade,
  amount       numeric(10,2) not null check (amount > 0),
  gcash_number text not null default '',
  gcash_name   text not null default '',
  status       text not null default 'requested' check (status in ('requested','paid','rejected')),
  reference    text not null default '',
  note         text not null default '',
  created_at   timestamptz not null default now(),
  done_at      timestamptz,
  done_by      uuid
);
create index if not exists mb_withdrawals_status on public.mb_withdrawals (status, created_at);

alter table public.mb_wallets     enable row level security;
alter table public.mb_wallet_tx   enable row level security;
alter table public.mb_topups      enable row level security;
alter table public.mb_withdrawals enable row level security;
revoke all on public.mb_wallets, public.mb_wallet_tx, public.mb_topups, public.mb_withdrawals from anon, authenticated;

do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant select, update on public.mb_topups to service_role;
  end if;
end $$;

-- 2. Settings -------------------------------------------------------------------
insert into public.mb_settings (key, value) values
  ('wallet_min_balance', '200'),     -- needed in the wallet to accept a cash booking
  ('welcome_credit', '200'),         -- free credit when a therapist is approved (0 = none)
  ('welcome_credit_days', '30'),     -- days before unused free credit expires
  ('welcome_budget_month', '10000'), -- most free credit given per month (0 = no limit)
  ('withdraw_min', '500'),           -- smallest withdrawal
  ('topup_min', '100'),              -- smallest GCash top-up
  ('topup_max', '10000')             -- biggest GCash top-up
on conflict (key) do nothing;

-- 3. Wallet core (internal: not callable from the app) --------------------------
-- free credit counts only until it expires
create or replace function public.mb_wallet_expire(p_therapist uuid)
returns void language plpgsql security definer set search_path = public as $$
declare w mb_wallets;
begin
  select * into w from mb_wallets where therapist_id = p_therapist for update;
  if found and w.free > 0 and w.free_expires_at is not null and w.free_expires_at < now() then
    update mb_wallets set free = 0, updated_at = now() where therapist_id = p_therapist;
    insert into mb_wallet_tx (therapist_id, kind, main_amount, free_amount, main_after, free_after, note)
    values (p_therapist, 'free_expired', 0, -w.free, w.main, 0, 'Free credit expired');
  end if;
end $$;

-- move money in/out of a wallet and write the history line. Returns false if it was already done.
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
  if p_booking is not null and p_kind in ('commission','earning','fee_share')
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

-- commission a cash booking still owes after the deposit Massage Buddy already holds (can be negative)
create or replace function public.mb_booking_net_commission(b public.mb_bookings)
returns numeric language sql immutable as $$
  select case when b.payment_method = 'cash'
              then b.commission - case when b.paid_at is not null then b.deposit_amount else 0 end
              else 0 end;
$$;

-- what the wallet can spend now, and what is kept for accepted cash bookings
create or replace function public.mb_wallet_state(p_therapist uuid, p_skip_booking bigint default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare w mb_wallets; v_res numeric;
begin
  perform mb_wallet_expire(p_therapist);
  select * into w from mb_wallets where therapist_id = p_therapist;
  select coalesce(sum(greatest(0, mb_booking_net_commission(b))), 0) into v_res
  from mb_bookings b where b.therapist_id = p_therapist and b.payment_method = 'cash'
    and b.status in ('confirmed','on_the_way','in_progress') and b.id is distinct from p_skip_booking;
  return jsonb_build_object('main', coalesce(w.main, 0), 'free', coalesce(w.free, 0),
    'free_expires_at', case when coalesce(w.free, 0) > 0 then w.free_expires_at end,
    'total', coalesce(w.main, 0) + coalesce(w.free, 0), 'reserved', v_res,
    'available', coalesce(w.main, 0) + coalesce(w.free, 0) - v_res);
end $$;

-- welcome free credit (once per therapist, within the monthly budget)
create or replace function public.mb_wallet_welcome(p_therapist uuid)
returns numeric language plpgsql security definer set search_path = public as $$
declare
  v_amt numeric := mb_setting_int('welcome_credit', 0);
  v_budget numeric := mb_setting_int('welcome_budget_month', 0);
  v_used numeric;
begin
  if v_amt <= 0 or exists (select 1 from mb_wallet_tx where therapist_id = p_therapist and kind = 'welcome') then return 0; end if;
  if v_budget > 0 then
    select coalesce(sum(free_amount), 0) into v_used from mb_wallet_tx
    where kind = 'welcome' and date_trunc('month', created_at at time zone 'Asia/Manila') = date_trunc('month', now() at time zone 'Asia/Manila');
    if v_used + v_amt > v_budget then
      perform mb_notify(a.user_id, 'Welcome credit budget used up', 'A new therapist was approved but this month''s free credit budget is used up. Raise it in Settings or add credit by hand in Money.', 'admin.html#money')
      from mb_admins a;
      return 0;
    end if;
  end if;
  if not mb_wallet_move(p_therapist, 'welcome', 0, v_amt, null, null, '') then return 0; end if;
  update mb_wallets set free_expires_at = now() + make_interval(days => greatest(1, mb_setting_int('welcome_credit_days', 30)))
  where therapist_id = p_therapist;
  perform mb_notify(p_therapist, 'Welcome gift: ₱' || to_char(v_amt, 'FM999,999') || ' free credit 🎁',
    'We added ₱' || to_char(v_amt, 'FM999,999') || ' free credit to your wallet. It pays your commission on cash bookings. Use it within ' ||
    mb_setting_int('welcome_credit_days', 30) || ' days.', 'therapist.html#earnings');
  return v_amt;
end $$;

-- 4. Automatic wallet moves (triggers) ---------------------------------------------
-- before a cash booking is accepted: the wallet must cover the minimum and the commission
create or replace function public.mb_bookings_wallet_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare s jsonb; v_net numeric; v_need numeric; v_min numeric := mb_setting_int('wallet_min_balance', 0);
begin
  if new.status = 'confirmed' and old.status = 'pending' and new.payment_method = 'cash' then
    v_net := greatest(0, mb_booking_net_commission(new));
    v_need := greatest(v_min, v_net);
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

-- after a booking changes: commission / earnings / fee share go through the wallet
create or replace function public.mb_bookings_wallet_after()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_net numeric; v_free numeric; w mb_wallets;
begin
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
end $$;

drop trigger if exists mb_bookings_wallet_check on public.mb_bookings;
create trigger mb_bookings_wallet_check before update of status on public.mb_bookings
  for each row execute function public.mb_bookings_wallet_check();
drop trigger if exists mb_bookings_wallet_after on public.mb_bookings;
create trigger mb_bookings_wallet_after after update of status, therapist_fee_share on public.mb_bookings
  for each row execute function public.mb_bookings_wallet_after();

-- welcome credit when a therapist is approved
create or replace function public.mb_therapists_welcome()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'approved' and old.status is distinct from 'approved' then
    perform mb_wallet_welcome(new.id);
  end if;
  return null;
end $$;
drop trigger if exists mb_therapists_welcome on public.mb_therapists;
create trigger mb_therapists_welcome after update of status on public.mb_therapists
  for each row execute function public.mb_therapists_welcome();

-- 5. Top-ups (started and finished by the Edge Functions only) ----------------------
create or replace function public.mb_topup_start(p_therapist uuid, p_amount numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_id bigint; v_min int := mb_setting_int('topup_min', 100); v_max int := mb_setting_int('topup_max', 10000);
begin
  if not exists (select 1 from mb_therapists where id = p_therapist) then
    return jsonb_build_object('ok', false, 'error', 'Therapists only.');
  end if;
  if p_amount is null or p_amount <> round(p_amount) or p_amount < v_min or p_amount > v_max then
    return jsonb_build_object('ok', false, 'error', 'Top-up must be ₱' || v_min || ' to ₱' || to_char(v_max, 'FM999,999') || ' (whole pesos).');
  end if;
  insert into mb_topups (therapist_id, amount) values (p_therapist, p_amount) returning id into v_id;
  return jsonb_build_object('ok', true, 'id', v_id, 'amount', p_amount);
end $$;

create or replace function public.mb_topup_paid(p_topup bigint, p_session text, p_payment_id text, p_amount_centavos bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare t mb_topups;
begin
  select * into t from mb_topups where id = p_topup for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'top-up not found'); end if;
  if t.status = 'paid' then return jsonb_build_object('ok', true, 'already', true); end if;
  if p_amount_centavos <> round(t.amount * 100) then
    return jsonb_build_object('ok', false, 'reason', 'amount mismatch', 'expected', round(t.amount * 100), 'got', p_amount_centavos);
  end if;
  update mb_topups set status = 'paid', paid_at = now(),
         paymongo_session_id = coalesce(nullif(p_session, ''), paymongo_session_id),
         paymongo_payment_id = coalesce(nullif(p_payment_id, ''), paymongo_payment_id)
  where id = t.id;
  perform mb_wallet_move(t.therapist_id, 'topup', t.amount, 0, null, t.id, '');
  perform mb_notify(t.therapist_id, 'Top-up received ✅', '₱' || to_char(t.amount, 'FM999,999') || ' was added to your wallet.', 'therapist.html#earnings');
  return jsonb_build_object('ok', true);
end $$;

-- 6. Therapist: wallet page, withdraw --------------------------------------------
create or replace function public.mb_my_wallet()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login();
begin
  if not exists (select 1 from mb_therapists where id = v_uid) then raise exception 'Therapists only.'; end if;
  update mb_topups set status = 'expired' where therapist_id = v_uid and status = 'pending' and created_at < now() - interval '1 day';
  return mb_wallet_state(v_uid) || jsonb_build_object(
    'min_balance', mb_setting_int('wallet_min_balance', 0), 'withdraw_min', mb_setting_int('withdraw_min', 500),
    'topup_min', mb_setting_int('topup_min', 100), 'topup_max', mb_setting_int('topup_max', 10000),
    'online', coalesce((select value from mb_settings where key = 'online_payments'), '') in ('test','live'),
    'tx', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'kind', kind, 'main', main_amount, 'free', free_amount,
              'after', main_after + free_after, 'booking_id', booking_id, 'note', note, 'created_at', created_at) order by id desc), '[]')
           from (select * from mb_wallet_tx where therapist_id = v_uid order by id desc limit 60) x),
    'topups', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'amount', amount, 'status', status, 'created_at', created_at) order by id desc), '[]')
               from (select * from mb_topups where therapist_id = v_uid order by id desc limit 10) x),
    'withdrawals', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'amount', amount, 'status', status, 'gcash_number', gcash_number,
                      'reference', reference, 'note', note, 'created_at', created_at, 'done_at', done_at) order by id desc), '[]')
                    from (select * from mb_withdrawals where therapist_id = v_uid order by id desc limit 20) x));
end $$;

create or replace function public.mb_wallet_withdraw(p_amount numeric, p_gcash_number text, p_gcash_name text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := mb_require_therapist();
  v_min int := mb_setting_int('withdraw_min', 500);
  w mb_wallets; s jsonb; v_id bigint; v_name text;
begin
  if p_amount is null or p_amount <= 0 or p_amount <> round(p_amount, 2) then raise exception 'Enter a valid amount.'; end if;
  if p_amount < v_min then raise exception 'The smallest withdrawal is ₱%.', v_min; end if;
  if length(regexp_replace(coalesce(p_gcash_number, ''), '\D', '', 'g')) < 10 then raise exception 'Please enter your GCash number.'; end if;
  if length(trim(coalesce(p_gcash_name, ''))) < 3 then raise exception 'Please enter the name on your GCash account.'; end if;

  insert into mb_wallets (therapist_id) values (v_uid) on conflict (therapist_id) do nothing;
  perform mb_wallet_expire(v_uid);
  select * into w from mb_wallets where therapist_id = v_uid for update;
  if p_amount > w.main then
    raise exception 'You can withdraw up to ₱% (free credit cannot be withdrawn).', to_char(greatest(0, w.main), 'FM999,999.00');
  end if;
  s := mb_wallet_state(v_uid);
  if (s->>'available')::numeric - p_amount < 0 then
    raise exception 'Part of your wallet is kept for the commission of your accepted cash bookings. You can withdraw up to ₱% now.',
      to_char(greatest(0, least(w.main, (s->>'available')::numeric)), 'FM999,999.00');
  end if;

  insert into mb_withdrawals (therapist_id, amount, gcash_number, gcash_name)
  values (v_uid, p_amount, left(trim(p_gcash_number), 20), left(trim(p_gcash_name), 80)) returning id into v_id;
  perform mb_wallet_move(v_uid, 'withdraw', -p_amount, 0, null, v_id, 'Withdrawal to GCash ' || left(trim(p_gcash_number), 20));
  select display_name into v_name from mb_therapists where id = v_uid;
  perform mb_notify(a.user_id, 'Withdrawal request 💸', coalesce(v_name, 'A therapist') || ' asked for ₱' || to_char(p_amount, 'FM999,999.00') ||
    ' to GCash ' || left(trim(p_gcash_number), 20) || '.', 'admin.html#money') from mb_admins a;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;

-- 7. Admin: wallets, withdrawals, adjustments -----------------------------------
create or replace function public.mb_admin_wallets()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return jsonb_build_object(
    'wallets', (select coalesce(jsonb_agg(x order by (x->>'total')::numeric), '[]') from (
      select mb_wallet_state(t.id) || jsonb_build_object('id', t.id, 'display_name', t.display_name, 'phone', p.phone, 'status', t.status,
        'completed', (select count(*) from mb_bookings b where b.therapist_id = t.id and b.status = 'completed')) as x
      from mb_therapists t join mb_profiles p on p.id = t.id) z),
    'withdrawals', (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'therapist_id', w.therapist_id, 'name', t.display_name,
        'amount', w.amount, 'gcash_number', w.gcash_number, 'gcash_name', w.gcash_name, 'status', w.status, 'reference', w.reference,
        'note', w.note, 'created_at', w.created_at, 'done_at', w.done_at)
        order by case w.status when 'requested' then 0 else 1 end, w.created_at desc), '[]')
      from (select * from mb_withdrawals order by created_at desc limit 200) w join mb_therapists t on t.id = w.therapist_id),
    'topups', (select coalesce(jsonb_agg(jsonb_build_object('id', u.id, 'name', t.display_name, 'amount', u.amount, 'status', u.status,
        'created_at', u.created_at) order by u.id desc), '[]')
      from (select * from mb_topups where status = 'paid' order by id desc limit 50) u join mb_therapists t on t.id = u.therapist_id),
    'free_given_month', (select coalesce(sum(free_amount), 0) from mb_wallet_tx where kind = 'welcome'
      and date_trunc('month', created_at at time zone 'Asia/Manila') = date_trunc('month', now() at time zone 'Asia/Manila')));
end $$;

create or replace function public.mb_admin_wallet_tx(p_therapist uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object('kind', kind, 'main', main_amount, 'free', free_amount, 'after', main_after + free_after,
            'booking_id', booking_id, 'note', note, 'created_at', created_at) order by id desc), '[]')
          from (select * from mb_wallet_tx where therapist_id = p_therapist order by id desc limit 100) x);
end $$;

create or replace function public.mb_admin_withdrawal_set(p_id bigint, p_status text, p_reference text default '', p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_admin(); w mb_withdrawals;
begin
  if p_status not in ('paid','rejected') then raise exception 'Choose paid or rejected.'; end if;
  select * into w from mb_withdrawals where id = p_id for update;
  if not found then raise exception 'Withdrawal not found.'; end if;
  if w.status <> 'requested' then raise exception 'This withdrawal is already %.', w.status; end if;
  if p_status = 'rejected' and length(trim(coalesce(p_note, ''))) < 3 then raise exception 'Please write the reason for the therapist.'; end if;
  update mb_withdrawals set status = p_status, reference = left(coalesce(p_reference, ''), 80), note = left(coalesce(p_note, ''), 200),
         done_at = now(), done_by = v_uid where id = w.id;
  if p_status = 'rejected' then
    perform mb_wallet_move(w.therapist_id, 'withdraw_back', w.amount, 0, null, w.id, 'Withdrawal returned: ' || left(coalesce(p_note, ''), 120), v_uid);
    perform mb_notify(w.therapist_id, 'Withdrawal not sent', '₱' || to_char(w.amount, 'FM999,999.00') || ' is back in your wallet. ' || coalesce(p_note, ''), 'therapist.html#earnings');
  else
    perform mb_notify(w.therapist_id, 'Withdrawal sent 💸', '₱' || to_char(w.amount, 'FM999,999.00') || ' was sent to your GCash ' || w.gcash_number ||
      case when coalesce(p_reference, '') <> '' then ' (ref ' || p_reference || ').' else '.' end, 'therapist.html#earnings');
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- add or take money by hand (e.g. the therapist paid you cash, a correction, extra free credit)
create or replace function public.mb_admin_wallet_adjust(p_therapist uuid, p_amount numeric, p_free boolean, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_admin();
begin
  if p_amount is null or p_amount = 0 then raise exception 'Enter an amount (minus to take money out).'; end if;
  if length(trim(coalesce(p_note, ''))) < 3 then raise exception 'Please write a short note (the therapist sees it).'; end if;
  if not exists (select 1 from mb_therapists where id = p_therapist) then raise exception 'Therapist not found.'; end if;
  if coalesce(p_free, false) then
    perform mb_wallet_move(p_therapist, 'adjust', 0, round(p_amount, 2), null, null, trim(p_note), v_uid);
    if p_amount > 0 then
      update mb_wallets set free_expires_at = greatest(coalesce(free_expires_at, now()), now() + make_interval(days => greatest(1, mb_setting_int('welcome_credit_days', 30))))
      where therapist_id = p_therapist;
    end if;
  else
    perform mb_wallet_move(p_therapist, 'adjust', round(p_amount, 2), 0, null, null, trim(p_note), v_uid);
  end if;
  perform mb_notify(p_therapist, case when p_amount > 0 then 'Money added to your wallet' else 'Money taken from your wallet' end,
    '₱' || to_char(abs(p_amount), 'FM999,999.00') || case when coalesce(p_free, false) then ' free credit' else '' end || ': ' || trim(p_note), 'therapist.html#earnings');
  return jsonb_build_object('ok', true);
end $$;

-- the old "record payment" button now also moves the wallet
create or replace function public.mb_admin_record_money(p_therapist uuid, p_amount numeric, p_direction text,
                                                        p_reference text default '', p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_admin();
begin
  if p_amount is null or p_amount <= 0 then raise exception 'Enter an amount above zero.'; end if;
  if p_direction not in ('to_platform','to_therapist') then raise exception 'Unknown direction.'; end if;
  insert into mb_settlements (therapist_id, amount, reference, note, created_by, direction)
  values (p_therapist, round(p_amount, 2), left(coalesce(p_reference,''),80), left(coalesce(p_note,''),200), v_uid, p_direction);
  perform mb_wallet_move(p_therapist, 'adjust', case when p_direction = 'to_platform' then round(p_amount, 2) else -round(p_amount, 2) end, 0, null, null,
    case when p_direction = 'to_platform' then 'You paid Massage Buddy' else 'Paid out to you' end ||
    case when coalesce(p_reference, '') <> '' then ' (ref ' || p_reference || ')' else '' end, v_uid);
  perform mb_notify(p_therapist,
    case when p_direction = 'to_therapist' then 'Payout sent 💸' else 'Payment received' end,
    case when p_direction = 'to_therapist' then 'Massage Buddy sent you ₱' else 'Thank you! We added ₱' end || to_char(p_amount,'FM999,999.00') ||
    case when p_direction = 'to_therapist' then '.' else ' to your wallet.' end, 'therapist.html#earnings');
  return jsonb_build_object('ok', true);
end $$;

-- settings: + wallet keys
create or replace function public.mb_admin_save_setting(p_key text, p_value text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  if p_key not in ('commission_pct','buffer_min','lead_min','slot_step_min','accept_min','cancel_hours','booking_days',
                   'support_phone','support_email','online_payments','pay_minutes','deposit_amount',
                   'wallet_min_balance','welcome_credit','welcome_credit_days','welcome_budget_month','withdraw_min','topup_min','topup_max') then
    raise exception 'Unknown setting.';
  end if;
  if p_key = 'online_payments' then
    if coalesce(p_value,'') not in ('','test','live') then raise exception 'Choose off, test or live.'; end if;
  elsif p_key in ('topup_max','welcome_budget_month') then
    if coalesce(p_value,'') !~ '^\d{1,6}$' then raise exception 'Please enter a whole number.'; end if;
  elsif p_key not in ('support_phone','support_email') and (coalesce(p_value,'') !~ '^\d{1,4}$') then raise exception 'Please enter a whole number.';
  end if;
  if p_key = 'commission_pct' and p_value::int > 90 then raise exception 'Commission must be 0 to 90%%.'; end if;
  if p_key = 'slot_step_min' and p_value::int not in (15,30,60) then raise exception 'Slot step must be 15, 30 or 60.'; end if;
  if p_key = 'pay_minutes' and p_value::int not between 5 and 60 then raise exception 'Payment time must be 5 to 60 minutes.'; end if;
  if p_key = 'deposit_amount' and p_value::int > 2000 then raise exception 'Deposit must be ₱0 to ₱2,000.'; end if;
  if p_key = 'topup_min' and p_value::int < 20 then raise exception 'The smallest top-up must be at least ₱20 (GCash minimum).'; end if;
  if p_key = 'topup_max' and p_value::int < mb_setting_int('topup_min', 100) then raise exception 'The biggest top-up must be more than the smallest.'; end if;
  if p_key = 'welcome_credit_days' and p_value::int < 1 then raise exception 'Enter at least 1 day.'; end if;
  insert into mb_settings (key, value) values (p_key, trim(coalesce(p_value,''))) on conflict (key) do update set value = excluded.value;
  return mb_admin_settings();
end $$;

-- 8. Start the wallets once: old balances move in, approved therapists get the welcome credit
do $$
declare t record; v_bal numeric;
begin
  if not exists (select 1 from mb_settings where key = 'wallet_started_at') then
    for t in select id from mb_therapists loop
      insert into mb_wallets (therapist_id) values (t.id) on conflict (therapist_id) do nothing;
      -- old balance: positive = therapist owed Massage Buddy
      v_bal := coalesce((mb_therapist_money(t.id)->>'balance')::numeric, 0);
      if v_bal <> 0 then
        perform mb_wallet_move(t.id, 'opening', -v_bal, 0, null, null, 'Balance before the wallet');
      end if;
    end loop;
    insert into mb_settings (key, value) values ('wallet_started_at', to_char(now(), 'YYYY-MM-DD"T"HH24:MI:SS')) on conflict (key) do nothing;
  end if;
  for t in select id from mb_therapists where status = 'approved' loop
    perform mb_wallet_welcome(t.id);
  end loop;
end $$;

-- 9. Permissions ------------------------------------------------------------------
revoke all on function public.mb_wallet_expire(uuid) from public, anon, authenticated;
revoke all on function public.mb_wallet_move(uuid, text, numeric, numeric, bigint, bigint, text, uuid) from public, anon, authenticated;
revoke all on function public.mb_wallet_state(uuid, bigint) from public, anon, authenticated;
revoke all on function public.mb_wallet_welcome(uuid) from public, anon, authenticated;
revoke all on function public.mb_booking_net_commission(public.mb_bookings) from public, anon, authenticated;
revoke all on function public.mb_bookings_wallet_check() from public, anon, authenticated;
revoke all on function public.mb_bookings_wallet_after() from public, anon, authenticated;
revoke all on function public.mb_therapists_welcome() from public, anon, authenticated;
revoke all on function public.mb_topup_start(uuid, numeric) from public, anon, authenticated;
revoke all on function public.mb_topup_paid(bigint, text, text, bigint) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.mb_topup_start(uuid, numeric) to service_role;
    grant execute on function public.mb_topup_paid(bigint, text, text, bigint) to service_role;
  end if;
end $$;
revoke all on function public.mb_my_wallet() from public, anon;
grant execute on function public.mb_my_wallet() to authenticated;
revoke all on function public.mb_wallet_withdraw(numeric, text, text) from public, anon;
grant execute on function public.mb_wallet_withdraw(numeric, text, text) to authenticated;
revoke all on function public.mb_admin_wallets() from public, anon;
grant execute on function public.mb_admin_wallets() to authenticated;
revoke all on function public.mb_admin_wallet_tx(uuid) from public, anon;
grant execute on function public.mb_admin_wallet_tx(uuid) to authenticated;
revoke all on function public.mb_admin_withdrawal_set(bigint, text, text, text) from public, anon;
grant execute on function public.mb_admin_withdrawal_set(bigint, text, text, text) to authenticated;
revoke all on function public.mb_admin_wallet_adjust(uuid, numeric, boolean, text) from public, anon;
grant execute on function public.mb_admin_wallet_adjust(uuid, numeric, boolean, text) to authenticated;
revoke all on function public.mb_admin_record_money(uuid, numeric, text, text, text) from public, anon;
grant execute on function public.mb_admin_record_money(uuid, numeric, text, text, text) to authenticated;

-- 10. Check (should show ok = 1) ---------------------------------------------------
select case when
    exists (select 1 from information_schema.tables where table_schema = 'public' and table_name = 'mb_wallets')
    and exists (select 1 from information_schema.tables where table_schema = 'public' and table_name = 'mb_wallet_tx')
    and exists (select 1 from information_schema.tables where table_schema = 'public' and table_name = 'mb_topups')
    and exists (select 1 from information_schema.tables where table_schema = 'public' and table_name = 'mb_withdrawals')
    and exists (select 1 from pg_trigger where tgname = 'mb_bookings_wallet_after')
    and exists (select 1 from pg_trigger where tgname = 'mb_therapists_welcome')
    and exists (select 1 from pg_proc where proname = 'mb_topup_paid')
    and exists (select 1 from mb_settings where key = 'wallet_started_at')
  then 1 else 0 end as ok;
