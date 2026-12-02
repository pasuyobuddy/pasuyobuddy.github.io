-- =====================================================================
-- Mira Wellness - commission note switch v1.25 (2026-12-02)
--
-- What it does:
--   * Admin can switch the small "Commission 20%" note on or off
--     (it is shown on the therapist's Services page).
--   * Admin > Settings > "Show the commission note to therapists".
--
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- Needs v1.24 first.
-- =====================================================================

insert into public.mb_settings (key, value) values ('show_commission_note', '1') on conflict (key) do nothing;

create or replace function public.mb_public_settings()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'booking_days',    mb_setting_int('booking_days', 14),
    'lead_min',        mb_setting_int('lead_min', 120),
    'cancel_hours',    mb_setting_int('cancel_hours', 3),
    'accept_min',      mb_setting_int('accept_min', 15),
    'pay_minutes',     mb_setting_int('pay_minutes', 15),
    'deposit_amount',  case when coalesce((select value from mb_settings where key='online_payments'), '') in ('test','live')
                            then mb_setting_int('deposit_amount', 0) else 0 end,
    'online_payments', coalesce((select value from mb_settings where key='online_payments'), ''),
    'support_phone',   coalesce((select value from mb_settings where key='support_phone'), ''),
    'support_email',   coalesce((select value from mb_settings where key='support_email'), ''),
    'cancel_fee_accepted_pct', mb_setting_int('cancel_fee_accepted_pct', 20),
    'cancel_fee_onway_pct',    mb_setting_int('cancel_fee_onway_pct', 50),
    'noshow_fee_pct',          mb_setting_int('noshow_fee_pct', 50),
    'fee_therapist_share_pct', mb_setting_int('fee_therapist_share_pct', 80),
    'refund_hold_min',         mb_setting_int('refund_hold_min', 120),
    'open_request_min',        mb_setting_int('open_request_min', 30),
    'resend_min',              mb_setting_int('resend_min', 15),
    'commission_pct',          mb_setting_int('commission_pct', 20),
    'show_commission_note',    coalesce((select value from mb_settings where key = 'show_commission_note'), '1'));
$$;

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
  elsif p_key = 'show_commission_note' then
    if v not in ('0','1') then raise exception 'Use 1 (show) or 0 (hide).'; end if;
  elsif p_key = 'pay_after_accept' then
    if v not in ('0','1') then raise exception 'Use 1 (on) or 0 (off).'; end if;
  else raise exception 'Unknown setting.'; end if;
  insert into mb_settings (key, value) values (p_key, v) on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('ok', true);
end $$;

grant execute on function public.mb_public_settings() to anon, authenticated;
revoke all on function public.mb_admin_save_setting2(text, text) from public, anon;
grant execute on function public.mb_admin_save_setting2(text, text) to authenticated;

select case when exists (select 1 from mb_settings where key = 'show_commission_note')
             and (select pg_get_functiondef(p.oid) like '%show_commission_note%' from pg_proc p where p.proname = 'mb_admin_save_setting2') then 1 else 0 end as ok;
