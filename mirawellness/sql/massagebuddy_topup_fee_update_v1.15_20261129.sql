-- =====================================================================
-- Massage Buddy - top-up GCash fee update v1.15 (2026-11-29)
--
-- What it does:
--   * The therapist pays the GCash (PayMongo) fee on wallet top-ups, on top
--     of the amount. Example 2.5%: top up ₱500 -> pays ₱513 -> wallet gets ₱500.
--   * The % is in Admin > Settings > Therapist wallet (0 = Massage Buddy pays it).
--
-- How to run:
--   Supabase > SQL Editor > New query > paste ALL of this > Run.
--   Run it AFTER v1.14 (wallet). Safe to run again. Ends with ok = 1.
--   Then update the Edge Function mb-pay with the new code.
-- =====================================================================

set lock_timeout = '15s';

alter table public.mb_topups add column if not exists fee numeric(10,2) not null default 0;
insert into public.mb_settings (key, value) values ('topup_fee_pct', '2.5') on conflict (key) do nothing;

create or replace function public.mb_topup_fee_pct()
returns numeric language sql stable security definer set search_path = public as $$
  select greatest(0, least(10, coalesce((select nullif(value, '')::numeric from mb_settings
         where key = 'topup_fee_pct' and value ~ '^\d{1,2}(\.\d{1,2})?$'), 0)));
$$;

create or replace function public.mb_topup_start(p_therapist uuid, p_amount numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_id bigint; v_pct numeric := mb_topup_fee_pct(); v_fee numeric; v_min int := mb_setting_int('topup_min', 100); v_max int := mb_setting_int('topup_max', 10000);
begin
  if not exists (select 1 from mb_therapists where id = p_therapist) then
    return jsonb_build_object('ok', false, 'error', 'Therapists only.');
  end if;
  if p_amount is null or p_amount <> round(p_amount) or p_amount < v_min or p_amount > v_max then
    return jsonb_build_object('ok', false, 'error', 'Top-up must be ₱' || v_min || ' to ₱' || to_char(v_max, 'FM999,999') || ' (whole pesos).');
  end if;
  v_fee := ceil(p_amount * v_pct / 100.0);   -- GCash fee paid by the therapist, whole pesos
  insert into mb_topups (therapist_id, amount, fee) values (p_therapist, p_amount, v_fee) returning id into v_id;
  return jsonb_build_object('ok', true, 'id', v_id, 'amount', p_amount, 'fee', v_fee, 'total', p_amount + v_fee);
end $$;

create or replace function public.mb_topup_paid(p_topup bigint, p_session text, p_payment_id text, p_amount_centavos bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare t mb_topups;
begin
  select * into t from mb_topups where id = p_topup for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'top-up not found'); end if;
  if t.status = 'paid' then return jsonb_build_object('ok', true, 'already', true); end if;
  if p_amount_centavos <> round((t.amount + t.fee) * 100) then
    return jsonb_build_object('ok', false, 'reason', 'amount mismatch', 'expected', round((t.amount + t.fee) * 100), 'got', p_amount_centavos);
  end if;
  update mb_topups set status = 'paid', paid_at = now(),
         paymongo_session_id = coalesce(nullif(p_session, ''), paymongo_session_id),
         paymongo_payment_id = coalesce(nullif(p_payment_id, ''), paymongo_payment_id)
  where id = t.id;
  perform mb_wallet_move(t.therapist_id, 'topup', t.amount, 0, null, t.id, '');
  perform mb_notify(t.therapist_id, 'Top-up received ✅', '₱' || to_char(t.amount, 'FM999,999') || ' was added to your wallet.', 'therapist.html#earnings');
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.mb_my_wallet()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login();
begin
  if not exists (select 1 from mb_therapists where id = v_uid) then raise exception 'Therapists only.'; end if;
  update mb_topups set status = 'expired' where therapist_id = v_uid and status = 'pending' and created_at < now() - interval '1 day';
  return mb_wallet_state(v_uid) || jsonb_build_object(
    'min_balance', mb_setting_int('wallet_min_balance', 0), 'withdraw_min', mb_setting_int('withdraw_min', 500),
    'topup_min', mb_setting_int('topup_min', 100), 'topup_max', mb_setting_int('topup_max', 10000), 'topup_fee_pct', mb_topup_fee_pct(),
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

create or replace function public.mb_admin_save_setting(p_key text, p_value text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  if p_key not in ('commission_pct','buffer_min','lead_min','slot_step_min','accept_min','cancel_hours','booking_days',
                   'support_phone','support_email','online_payments','pay_minutes','deposit_amount',
                   'wallet_min_balance','welcome_credit','welcome_credit_days','welcome_budget_month','withdraw_min','topup_min','topup_max','topup_fee_pct') then
    raise exception 'Unknown setting.';
  end if;
  if p_key = 'online_payments' then
    if coalesce(p_value,'') not in ('','test','live') then raise exception 'Choose off, test or live.'; end if;
  elsif p_key = 'topup_fee_pct' then
    if coalesce(p_value,'') !~ '^\d{1,2}(\.\d{1,2})?$' then raise exception 'Enter a %% from 0 to 10 (e.g. 2.5).'; end if;
    if p_value::numeric > 10 then raise exception 'Enter a %% from 0 to 10 (e.g. 2.5).'; end if;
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

revoke all on function public.mb_topup_fee_pct() from public, anon, authenticated;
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

-- Check (should show ok = 1)
select case when
    exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'mb_topups' and column_name = 'fee')
    and exists (select 1 from mb_settings where key = 'topup_fee_pct')
    and exists (select 1 from pg_proc where proname = 'mb_topup_fee_pct')
  then 1 else 0 end as ok;
