-- Mira Wellness 1.77: Financial report for the admin (Money tab)
-- Safe to run more than once. Only reads data, changes nothing.
create or replace function public.mb_admin_finance(p_from date, p_to date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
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
    -- right now (not tied to the dates)
    'bal_main',    (select coalesce(sum(main),0) from mb_wallets),
    'bal_free',    (select coalesce(sum(free),0) from mb_wallets),
    'days', (select coalesce(jsonb_agg(jsonb_build_object('d', d, 'jobs', n, 'gross', g, 'commission', c, 'th', e) order by d desc), '[]') from (
        select (end_at at time zone 'Asia/Manila')::date as d, count(*) n, sum(price) g, sum(commission) c, sum(therapist_earning) e
        from mb_bookings where status = 'completed' and end_at >= v_from and end_at < v_to group by 1) x),
    'therapists', (select coalesce(jsonb_agg(jsonb_build_object('name', name, 'jobs', n, 'gross', g, 'commission', c, 'th', e) order by g desc), '[]') from (
        select t.display_name as name, count(*) n, sum(b.price) g, sum(b.commission) c, sum(b.therapist_earning) e
        from mb_bookings b join mb_therapists t on t.id = b.therapist_id
        where b.status = 'completed' and b.end_at >= v_from and b.end_at < v_to group by t.id, t.display_name) y)
  ) into r;
  return r;
end $$;
revoke all on function public.mb_admin_finance(date, date) from public, anon;
grant execute on function public.mb_admin_finance(date, date) to authenticated;
select 1 as ok;
