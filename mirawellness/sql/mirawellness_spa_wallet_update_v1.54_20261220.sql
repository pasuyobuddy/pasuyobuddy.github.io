-- Mira Wellness v1.54: Spa Partner, stage 3 (spa wallet, withdrawals, and what the spa owes each therapist).
-- Needs v1.53. It does not touch your ON/OFF switch. Safe to run more than once.
set lock_timeout = '15s';

-- 1. Tables (nobody can read them directly, only through the functions below)
create table if not exists public.mb_spa_wallets (
  spa_id     uuid primary key references public.mb_spas(id),
  main       numeric(12,2) not null default 0,
  updated_at timestamptz not null default now()
);
create table if not exists public.mb_spa_wallet_tx (
  id         bigserial primary key,
  spa_id     uuid not null references public.mb_spas(id),
  kind       text not null check (kind in ('earning','fee_share','withdraw','withdraw_back','adjust')),
  amount     numeric(12,2) not null,
  after      numeric(12,2) not null,
  booking_id bigint references public.mb_bookings(id) on delete set null,
  ref_id     bigint,
  note       text not null default '',
  created_by uuid,
  created_at timestamptz not null default now()
);
create index if not exists mb_spa_wallet_tx_spa on public.mb_spa_wallet_tx (spa_id, id desc);
-- each booking and each withdrawal counts only once
create unique index if not exists mb_spa_wallet_tx_booking_once on public.mb_spa_wallet_tx (booking_id, kind) where booking_id is not null;
create unique index if not exists mb_spa_wallet_tx_ref_once on public.mb_spa_wallet_tx (ref_id, kind) where ref_id is not null;
create table if not exists public.mb_spa_withdrawals (
  id           bigserial primary key,
  spa_id       uuid not null references public.mb_spas(id),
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
create index if not exists mb_spa_withdrawals_spa on public.mb_spa_withdrawals (spa_id, id desc);
-- what the spa says it paid to its therapist (outside the app): a record only, no money moves in Mira
create table if not exists public.mb_spa_pays (
  id           bigserial primary key,
  spa_id       uuid not null references public.mb_spas(id),
  therapist_id uuid not null references public.mb_therapists(id) on delete cascade,
  amount       numeric(10,2) not null check (amount > 0),
  note         text not null default '',
  created_at   timestamptz not null default now()
);
create index if not exists mb_spa_pays_who on public.mb_spa_pays (spa_id, therapist_id);
alter table public.mb_spa_wallets enable row level security;
alter table public.mb_spa_wallet_tx enable row level security;
alter table public.mb_spa_withdrawals enable row level security;
alter table public.mb_spa_pays enable row level security;
revoke all on public.mb_spa_wallets, public.mb_spa_wallet_tx, public.mb_spa_withdrawals, public.mb_spa_pays from public, anon, authenticated;

-- 2. The only way money moves in a spa wallet
create or replace function public.mb_spa_wallet_move(p_spa uuid, p_kind text, p_amount numeric, p_booking bigint default null, p_ref bigint default null, p_note text default '', p_by uuid default null)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_after numeric;
begin
  insert into mb_spa_wallets (spa_id) values (p_spa) on conflict (spa_id) do nothing;
  perform 1 from mb_spa_wallets where spa_id = p_spa for update;   -- one at a time
  if p_booking is not null and exists (select 1 from mb_spa_wallet_tx where booking_id = p_booking and kind = p_kind) then return false; end if;
  if p_ref is not null and exists (select 1 from mb_spa_wallet_tx where ref_id = p_ref and kind = p_kind) then return false; end if;
  update mb_spa_wallets set main = main + p_amount, updated_at = now() where spa_id = p_spa returning main into v_after;
  insert into mb_spa_wallet_tx (spa_id, kind, amount, after, booking_id, ref_id, note, created_by)
  values (p_spa, p_kind, p_amount, v_after, p_booking, p_ref, left(coalesce(p_note, ''), 200), p_by);
  return true;
end $$;

-- 3. A finished spa booking pays the spa (the therapist part below is the same as before)
create or replace function public.mb_bookings_wallet_after()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_net numeric; v_free numeric; w mb_wallets;
begin
  if new.spa_id is not null then   -- spa booking: the money is the spa's, never the therapist's wallet
    if new.status = 'completed' and old.status is distinct from 'completed' and new.payment_status = 'paid' and new.therapist_earning > 0
       and mb_spa_wallet_move(new.spa_id, 'earning', new.therapist_earning, new.id, null, new.type_name || ' #' || new.id) then
      perform mb_notify(new.spa_id, 'Money added to your spa wallet 💰', '₱' || to_char(new.therapist_earning, 'FM999,999.00') || ' from ' || new.type_name || ' booking #' || new.id || '.', 'spa.html#wallet');
    end if;
    if coalesce(new.therapist_fee_share, 0) > 0 and coalesce(old.therapist_fee_share, 0) = 0
       and mb_spa_wallet_move(new.spa_id, 'fee_share', new.therapist_fee_share, new.id, null, 'Cancellation fee share · #' || new.id) then
      perform mb_notify(new.spa_id, 'Cancellation fee added 💸', '₱' || to_char(new.therapist_fee_share, 'FM999,999.00') || ' from cancelled booking #' || new.id || '.', 'spa.html#wallet');
    end if;
    return null;
  end if;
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

-- spa bookings finished before this update: add their money now (each one only once)
do $$ declare b record; begin
  for b in select id, spa_id, type_name, therapist_earning as amt, 'earning' as kind from mb_bookings where spa_id is not null and status = 'completed' and payment_status = 'paid' and therapist_earning > 0
           union all select id, spa_id, type_name, therapist_fee_share, 'fee_share' from mb_bookings where spa_id is not null and therapist_fee_share > 0 order by id loop
    perform mb_spa_wallet_move(b.spa_id, b.kind, b.amt, b.id, null, case when b.kind = 'earning' then b.type_name || ' #' || b.id else 'Cancellation fee share · #' || b.id end);
  end loop;
end $$;

-- 4. What the spa owes each therapist: service fee of finished massages minus what the spa marked as paid
create or replace function public.mb_spa_pay_list(p_spa uuid, p_therapist uuid default null)
returns table (spa_id uuid, therapist_id uuid, jobs bigint, earned numeric, paid numeric, owed numeric)
language sql stable security definer set search_path = public as $$
  select j.spa_id, j.therapist_id, j.n, j.e, coalesce(p.a, 0), j.e - coalesce(p.a, 0)
  from (select b.spa_id, b.therapist_id, count(*) n, sum(b.spa_fee) e from mb_bookings b
        where b.spa_id is not null and b.status = 'completed' and (p_spa is null or b.spa_id = p_spa) and (p_therapist is null or b.therapist_id = p_therapist)
        group by 1, 2) j
  left join (select x.spa_id, x.therapist_id, sum(x.amount) a from mb_spa_pays x group by 1, 2) p on p.spa_id = j.spa_id and p.therapist_id = j.therapist_id;
$$;

-- 5. Spa owner
create or replace function public.mb_spa_wallet()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner();
begin
  return jsonb_build_object(
    'main', coalesce((select main from mb_spa_wallets where spa_id = v_uid), 0),
    'withdraw_min', mb_setting_int('withdraw_min', 500),
    'owed', (select coalesce(sum(owed), 0) from mb_spa_pay_list(v_uid)),
    'month', (select jsonb_build_object('jobs', count(*), 'paid', coalesce(sum(price), 0), 'commission', coalesce(sum(commission), 0), 'fees', coalesce(sum(spa_fee), 0),
                'net', coalesce(sum(therapist_earning - spa_fee), 0)) from mb_bookings where spa_id = v_uid and status = 'completed' and payment_status = 'paid' and end_at > now() - interval '30 days'),
    'tx', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'kind', kind, 'amount', amount, 'after', after, 'note', note, 'created_at', created_at) order by id desc), '[]')
           from (select * from mb_spa_wallet_tx where spa_id = v_uid order by id desc limit 60) x),
    'withdrawals', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'amount', amount, 'status', status, 'gcash_number', gcash_number, 'reference', reference, 'note', note,
                      'created_at', created_at) order by id desc), '[]') from (select * from mb_spa_withdrawals where spa_id = v_uid order by id desc limit 20) x),
    'pay', (select coalesce(jsonb_agg(jsonb_build_object('id', l.therapist_id, 'name', t.display_name, 'photo_url', t.photo_url, 'jobs', l.jobs, 'earned', l.earned, 'paid', l.paid, 'owed', l.owed)
              order by l.owed desc, t.display_name), '[]') from mb_spa_pay_list(v_uid) l join mb_therapists t on t.id = l.therapist_id),
    'pays', (select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'name', t.display_name, 'amount', x.amount, 'note', x.note, 'created_at', x.created_at,
               'can_undo', x.created_at > now() - interval '24 hours') order by x.id desc), '[]')
             from (select * from mb_spa_pays where spa_id = v_uid order by id desc limit 20) x join mb_therapists t on t.id = x.therapist_id));
end $$;

create or replace function public.mb_spa_withdraw(p_amount numeric, p_gcash_number text, p_gcash_name text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner(); v_min int := mb_setting_int('withdraw_min', 500); v_main numeric; v_id bigint; v_num text := regexp_replace(coalesce(p_gcash_number, ''), '\D', '', 'g');
begin
  if p_amount is null or p_amount <= 0 or p_amount <> round(p_amount, 2) then raise exception 'Enter a valid amount.'; end if;
  if p_amount < v_min then raise exception 'The smallest withdrawal is ₱%.', v_min; end if;
  if length(v_num) not between 10 and 12 then raise exception 'Please enter your GCash number.'; end if;
  if length(trim(coalesce(p_gcash_name, ''))) < 3 then raise exception 'Please enter the name on your GCash account.'; end if;
  insert into mb_spa_wallets (spa_id) values (v_uid) on conflict (spa_id) do nothing;
  select main into v_main from mb_spa_wallets where spa_id = v_uid for update;
  if p_amount > v_main then raise exception 'You can withdraw up to ₱%.', to_char(greatest(0, v_main), 'FM999,999,990.00'); end if;
  insert into mb_spa_withdrawals (spa_id, amount, gcash_number, gcash_name) values (v_uid, p_amount, v_num, left(trim(p_gcash_name), 80)) returning id into v_id;
  perform mb_spa_wallet_move(v_uid, 'withdraw', -p_amount, null, v_id, 'Withdrawal to GCash ' || v_num);
  perform mb_notify(a.user_id, 'Spa withdrawal request 💸', (select name from mb_spas where id = v_uid) || ' asked for ₱' || to_char(p_amount, 'FM999,999.00') || ' to GCash ' || v_num || '.', 'admin.html#money') from mb_admins a;
  return mb_spa_wallet();
end $$;

-- the spa marks that it paid its therapist (cash, GCash, ...): never more than what it owes
create or replace function public.mb_spa_pay(p_therapist uuid, p_amount numeric, p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner(); v_owed numeric;
begin
  perform pg_advisory_xact_lock(hashtext('mb_spa_pay_' || v_uid::text));
  select owed into v_owed from mb_spa_pay_list(v_uid, p_therapist);
  if v_owed is null then raise exception 'This therapist has no finished massage for your spa yet.'; end if;
  if p_amount is null or p_amount <= 0 or p_amount <> round(p_amount, 2) then raise exception 'Enter a valid amount.'; end if;
  if p_amount > v_owed then raise exception 'You owe this therapist ₱%. Please enter that amount or less.', to_char(greatest(0, v_owed), 'FM999,999,990.00'); end if;
  insert into mb_spa_pays (spa_id, therapist_id, amount, note) values (v_uid, p_therapist, p_amount, left(trim(coalesce(p_note, '')), 120));
  perform mb_notify(p_therapist, 'Your spa paid you 💵', (select name from mb_spas where id = v_uid) || ' marked ₱' || to_char(p_amount, 'FM999,999.00') || ' as paid to you. If you did not receive it, please talk to your spa.', 'therapist.html#earnings');
  return mb_spa_wallet();
end $$;

create or replace function public.mb_spa_pay_undo(p_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner(); p mb_spa_pays;
begin
  delete from mb_spa_pays where id = p_id and spa_id = v_uid and created_at > now() - interval '24 hours' returning * into p;
  if p.id is null then raise exception 'This can only be undone within 24 hours.'; end if;
  perform mb_notify(p.therapist_id, 'Payment record removed', (select name from mb_spas where id = v_uid) || ' removed the record of ₱' || to_char(p.amount, 'FM999,999.00') || ' paid to you.', 'therapist.html#earnings');
  return mb_spa_wallet();
end $$;

-- 6. Therapist: what each spa owes me
create or replace function public.mb_my_spa_pay()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_require_login();
begin
  return (select coalesce(jsonb_agg(jsonb_build_object('spa', s.name, 'phone', s.phone, 'jobs', l.jobs, 'earned', l.earned, 'paid', l.paid, 'owed', l.owed,
      'pays', (select coalesce(jsonb_agg(jsonb_build_object('amount', x.amount, 'note', x.note, 'created_at', x.created_at) order by x.id desc), '[]')
               from (select * from mb_spa_pays where spa_id = l.spa_id and therapist_id = v_uid order by id desc limit 10) x)) order by l.owed desc, s.name), '[]')
    from mb_spa_pay_list(null, v_uid) l join mb_spas s on s.id = l.spa_id);
end $$;

-- 7. Admin
create or replace function public.mb_admin_spa_money()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return jsonb_build_object(
    'wallets', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'name', s.name, 'phone', s.phone, 'status', s.status, 'main', coalesce(w.main, 0),
        'jobs', (select count(*) from mb_bookings b where b.spa_id = s.id and b.status = 'completed'),
        'owed', (select coalesce(sum(owed), 0) from mb_spa_pay_list(s.id))) order by s.name), '[]')
      from mb_spas s left join mb_spa_wallets w on w.spa_id = s.id where s.status in ('approved','suspended') or w.spa_id is not null),
    'withdrawals', (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'name', s.name, 'spa_status', s.status, 'amount', w.amount, 'gcash_number', w.gcash_number, 'gcash_name', w.gcash_name,
        'status', w.status, 'reference', w.reference, 'note', w.note, 'created_at', w.created_at) order by case w.status when 'requested' then 0 else 1 end, w.id desc), '[]')
      from (select * from mb_spa_withdrawals order by status = 'requested' desc, id desc limit 100) w join mb_spas s on s.id = w.spa_id));
end $$;

create or replace function public.mb_admin_spa_tx(p_spa uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object('kind', kind, 'amount', amount, 'after', after, 'note', note, 'created_at', created_at) order by id desc), '[]')
          from (select * from mb_spa_wallet_tx where spa_id = p_spa order by id desc limit 100) x);
end $$;

create or replace function public.mb_admin_spa_withdrawal_set(p_id bigint, p_status text, p_reference text default '', p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_admin(); w mb_spa_withdrawals;
begin
  if p_status is null or p_status not in ('paid','rejected') then raise exception 'Choose paid or rejected.'; end if;
  select * into w from mb_spa_withdrawals where id = p_id for update;
  if not found then raise exception 'Withdrawal not found.'; end if;
  if w.status <> 'requested' then raise exception 'This withdrawal is already %.', w.status; end if;
  if p_status = 'rejected' and length(trim(coalesce(p_note, ''))) < 3 then raise exception 'Please write the reason for the spa.'; end if;
  update mb_spa_withdrawals set status = p_status, reference = left(coalesce(p_reference, ''), 80), note = left(coalesce(p_note, ''), 200), done_at = now(), done_by = v_uid where id = w.id;
  if p_status = 'rejected' then
    perform mb_spa_wallet_move(w.spa_id, 'withdraw_back', w.amount, null, w.id, 'Withdrawal returned: ' || left(trim(p_note), 120), v_uid);
    perform mb_notify(w.spa_id, 'Withdrawal not sent', '₱' || to_char(w.amount, 'FM999,999.00') || ' is back in your spa wallet. ' || trim(p_note), 'spa.html#wallet');
  else
    perform mb_notify(w.spa_id, 'Withdrawal sent 💸', '₱' || to_char(w.amount, 'FM999,999.00') || ' was sent to your GCash ' || w.gcash_number ||
      case when coalesce(p_reference, '') <> '' then ' (ref ' || p_reference || ').' else '.' end, 'spa.html#wallet');
  end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.mb_admin_spa_adjust(p_spa uuid, p_amount numeric, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_admin();
begin
  if p_amount is null or round(p_amount, 2) = 0 then raise exception 'Enter an amount (minus to take money out).'; end if;
  if length(trim(coalesce(p_note, ''))) < 3 then raise exception 'Please write a short note (the spa sees it).'; end if;
  if not exists (select 1 from mb_spas where id = p_spa) then raise exception 'Spa not found.'; end if;
  perform mb_spa_wallet_move(p_spa, 'adjust', round(p_amount, 2), null, null, trim(p_note), v_uid);
  perform mb_notify(p_spa, case when p_amount > 0 then 'Money added to your spa wallet' else 'Money taken from your spa wallet' end, '₱' || to_char(abs(p_amount), 'FM999,999.00') || ': ' || trim(p_note), 'spa.html#wallet');
  return jsonb_build_object('ok', true);
end $$;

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
      'wallet', coalesce((select w.main from mb_spa_wallets w where w.spa_id = s.id), 0), 'agreed_at', s.agreed_at, 'created_at', s.created_at,
      'team', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.display_name, 'status', m.status, 'mira_status', t.status) order by t.display_name), '[]')
               from mb_spa_members m join mb_therapists t on t.id = m.therapist_id where m.spa_id = s.id))
      order by case s.status when 'pending' then 0 when 'approved' then 1 else 2 end, s.created_at desc), '[]')
    from mb_spas s join mb_profiles p on p.id = s.id));
end $function$;

create or replace function public.mb_admin_finance(p_from date, p_to date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_from timestamptz := (p_from::timestamp) at time zone 'Asia/Manila';
  v_to   timestamptz := ((p_to + 1)::timestamp) at time zone 'Asia/Manila';
  r jsonb;
begin
  perform mb_require_admin();
  if p_from is null or p_to is null or p_to < p_from then raise exception 'Please check the dates.'; end if;
  select jsonb_build_object(
    'from', p_from, 'to', p_to,
    -- massages finished in the period
    'jobs',        (select count(*) from mb_bookings where status = 'completed' and end_at >= v_from and end_at < v_to),
    'gross',       (select coalesce(sum(price),0) from mb_bookings where status = 'completed' and end_at >= v_from and end_at < v_to),
    'gross_cash',  (select coalesce(sum(price),0) from mb_bookings where status = 'completed' and payment_method = 'cash'  and end_at >= v_from and end_at < v_to),
    'gross_gcash', (select coalesce(sum(price),0) from mb_bookings where status = 'completed' and payment_method <> 'cash' and end_at >= v_from and end_at < v_to),
    'travel',      (select coalesce(sum(travel_fee),0) from mb_bookings where status = 'completed' and end_at >= v_from and end_at < v_to),
    'addons',      (select coalesce(sum(addons_total),0) from mb_bookings where status = 'completed' and end_at >= v_from and end_at < v_to),
    'commission',  (select coalesce(sum(commission),0) from mb_bookings where status = 'completed' and end_at >= v_from and end_at < v_to),
    'th_earning',  (select coalesce(sum(therapist_earning),0) from mb_bookings where status = 'completed' and end_at >= v_from and end_at < v_to),
    'disc_total',  (select coalesce(sum(discount),0) from mb_bookings where status = 'completed' and end_at >= v_from and end_at < v_to),
    'disc_mira',   (select coalesce(sum(discount_mira),0) from mb_bookings where status = 'completed' and end_at >= v_from and end_at < v_to),
    'disc_th',     (select coalesce(sum(discount_therapist),0) from mb_bookings where status = 'completed' and end_at >= v_from and end_at < v_to),
    'spa_earning', (select coalesce(sum(therapist_earning),0) from mb_bookings where spa_id is not null and status = 'completed' and end_at >= v_from and end_at < v_to),
    -- cancellations
    'cancelled',   (select count(*) from mb_bookings where status in ('cancelled','declined') and start_at >= v_from and start_at < v_to),
    'cancel_fees', (select coalesce(sum(cancel_fee),0) from mb_bookings where cancel_fee > 0 and start_at >= v_from and start_at < v_to),
    'fee_share',   (select coalesce(sum(therapist_fee_share),0) from mb_bookings where therapist_fee_share > 0 and start_at >= v_from and start_at < v_to),
    'refunds',     (select coalesce(sum(refund_amount),0) from mb_bookings where refund_amount > 0 and start_at >= v_from and start_at < v_to),
    -- wallet movements in the period
    'topups',      (select coalesce(sum(main_amount),0) from mb_wallet_tx where kind = 'topup' and created_at >= v_from and created_at < v_to),
    'withdrawn',   (select coalesce(sum(amount),0) from mb_withdrawals where status = 'paid' and done_at >= v_from and done_at < v_to),
    'w_pending',   (select coalesce(sum(amount),0) from mb_withdrawals where status = 'requested'),
    'commission_cash', (select coalesce(-sum(main_amount),0) from mb_wallet_tx where kind = 'commission' and created_at >= v_from and created_at < v_to),
    'penalties',   (select coalesce(-sum(main_amount),0) from mb_wallet_tx where kind = 'penalty' and created_at >= v_from and created_at < v_to),
    -- free credit (not real money)
    'free_given',  (select coalesce(sum(free_amount),0) from mb_wallet_tx where kind in ('welcome','referral','adjust') and free_amount > 0 and created_at >= v_from and created_at < v_to),
    'free_used',   (select coalesce(-sum(free_amount),0) from mb_wallet_tx where kind = 'commission' and created_at >= v_from and created_at < v_to),
    'free_expired',(select coalesce(-sum(free_amount),0) from mb_wallet_tx where kind = 'free_expired' and created_at >= v_from and created_at < v_to),
    'spa_withdrawn', (select coalesce(sum(amount),0) from mb_spa_withdrawals where status = 'paid' and done_at >= v_from and done_at < v_to),
    'spa_pending',   (select coalesce(sum(amount),0) from mb_spa_withdrawals where status = 'requested'),
    'spa_bal',       (select coalesce(sum(main),0) from mb_spa_wallets),
    -- right now (not tied to the dates)
    'bal_main',    (select coalesce(sum(main),0) from mb_wallets),
    'bal_free',    (select coalesce(sum(free),0) from mb_wallets),
    'days', (select coalesce(jsonb_agg(jsonb_build_object('d', d, 'jobs', n, 'gross', g, 'commission', c, 'th', e) order by d desc), '[]') from (
        select (end_at at time zone 'Asia/Manila')::date as d, count(*) n, sum(price) g, sum(commission) c, sum(therapist_earning) e
        from mb_bookings where status = 'completed' and end_at >= v_from and end_at < v_to group by 1) x),
    'therapists', (select coalesce(jsonb_agg(jsonb_build_object('name', name, 'jobs', n, 'gross', g, 'commission', c, 'th', e) order by g desc), '[]') from (
        select coalesce('🏢 ' || s.name, t.display_name) as name, count(*) n, sum(b.price) g, sum(b.commission) c, sum(b.therapist_earning) e
        from mb_bookings b join mb_therapists t on t.id = b.therapist_id left join mb_spas s on s.id = b.spa_id
        where b.status = 'completed' and b.end_at >= v_from and b.end_at < v_to group by coalesce(s.id, t.id), coalesce('🏢 ' || s.name, t.display_name)) y)
  ) into r;
  return r;
end $function$;

-- 8. Who can call what
do $$ declare f text; begin
  foreach f in array array['mb_spa_wallet_move(uuid,text,numeric,bigint,bigint,text,uuid)','mb_spa_pay_list(uuid,uuid)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon, authenticated';
  end loop;
  foreach f in array array['mb_spa_wallet()','mb_spa_withdraw(numeric,text,text)','mb_spa_pay(uuid,numeric,text)','mb_spa_pay_undo(bigint)','mb_my_spa_pay()',
    'mb_admin_spa_money()','mb_admin_spa_tx(uuid)','mb_admin_spa_withdrawal_set(bigint,text,text,text)','mb_admin_spa_adjust(uuid,numeric,text)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon';
    execute 'grant execute on function public.' || f || ' to authenticated';
  end loop;
end $$;

-- Check (should show ok = 1)
select case when to_regclass('public.mb_spa_wallets') is not null and to_regclass('public.mb_spa_pays') is not null
             and not has_table_privilege('authenticated', 'public.mb_spa_wallets', 'select')
             and not has_table_privilege('authenticated', 'public.mb_spa_withdrawals', 'select')
             and has_function_privilege('authenticated', 'public.mb_spa_withdraw(numeric,text,text)', 'execute')
             and not has_function_privilege('anon', 'public.mb_spa_withdraw(numeric,text,text)', 'execute')
             and not has_function_privilege('authenticated', 'public.mb_spa_wallet_move(uuid,text,numeric,bigint,bigint,text,uuid)', 'execute')
             and not exists (select 1 from mb_spa_wallets w where w.main <> (select coalesce(sum(amount), 0) from mb_spa_wallet_tx x where x.spa_id = w.spa_id)) then 1 else 0 end as ok;
