-- =====================================================================
-- Mira Wellness v1.45 (2026-12-12): repeat "unpaid" customers
--   * The pauses stay the same (30 min, 1 h, 1 day, settings in Admin).
--   * From the 3rd pause on, every admin gets a notification with the customer's name and number.
--   * Admin > Customers: new "Repeat unpaid" list (customers who were paused, or left accepted bookings unpaid 3+ times).
--   * Blocking a customer also blocks their mobile number: a new account using the same number is blocked automatically.
--     Unblocking removes the number from the list.
--   * ONE SWITCH in Admin > Customers: "Repeat-unpaid rules" ON / OFF. It starts OFF (closed testing). When OFF: nobody is paused for
--     unpaid bookings (existing pauses no longer stop bookings), no admin alerts, and the blocked-number check is skipped.
--     The Block / Unblock buttons still work for the account itself. The pause lengths are Admin > Settings as before.
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. Ends with ok = 1.
-- Needs v1.28 first.
-- =====================================================================

-- 0. the switch (OFF while testing; turn it ON in Admin > Customers)
insert into public.mb_settings (key, value) values ('unpaid_rules_on', '0') on conflict (key) do nothing;
create or replace function public.mb_unpaid_rules_on()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select value from mb_settings where key = 'unpaid_rules_on'), '0') = '1';
$$;
create or replace function public.mb_admin_unpaid_rules(p_on boolean default null)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  if p_on is not null then
    insert into mb_settings (key, value) values ('unpaid_rules_on', case when p_on then '1' else '0' end)
      on conflict (key) do update set value = excluded.value;
  end if;
  return jsonb_build_object('on', mb_unpaid_rules_on());
end $$;
revoke all on function public.mb_admin_unpaid_rules(boolean) from public, anon;
grant execute on function public.mb_admin_unpaid_rules(boolean) to authenticated;

-- 1. blocked numbers --------------------------------------------------------------------
create table if not exists public.mb_blocked_phones (
  phone      text primary key,          -- last 10 digits
  note       text not null default '',
  created_at timestamptz not null default now()
);
alter table public.mb_blocked_phones enable row level security;
revoke all on public.mb_blocked_phones from public, anon, authenticated;

create or replace function public.mb_norm_phone(p text)
returns text language sql immutable as $$
  select case when length(regexp_replace(coalesce(p, ''), '\D', '', 'g')) >= 9 then right(regexp_replace(p, '\D', '', 'g'), 10) else '' end;
$$;

-- a new or changed number that is on the list makes the account blocked
create or replace function public.mb_profiles_blocked_phone()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if mb_unpaid_rules_on() and mb_norm_phone(new.phone) <> '' and exists (select 1 from mb_blocked_phones where phone = mb_norm_phone(new.phone)) then new.blocked := true; end if;
  return new;
end $$;
drop trigger if exists mb_profiles_blocked_phone on public.mb_profiles;
create trigger mb_profiles_blocked_phone before insert or update of phone on public.mb_profiles
  for each row execute function public.mb_profiles_blocked_phone();

-- block / unblock (the number follows)
create or replace function public.mb_admin_set_blocked(p_user uuid, p_blocked boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_phone text;
begin
  perform mb_require_admin();
  select mb_norm_phone(phone) into v_phone from mb_profiles where id = p_user;
  if coalesce(p_blocked, false) then
    update mb_profiles set blocked = true where id = p_user;
    if coalesce(v_phone, '') <> '' then
      insert into mb_blocked_phones (phone, note) values (v_phone, 'blocked by admin') on conflict (phone) do nothing;
      update mb_profiles set blocked = true where mb_norm_phone(phone) = v_phone;
    end if;
  else
    update mb_profiles set blocked = false where id = p_user;
    if coalesce(v_phone, '') <> '' then delete from mb_blocked_phones where phone = v_phone; end if;
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- 2. tell the admins when someone keeps doing it ------------------------------------------
create or replace function public.mb_unpaid_pause_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare p mb_profiles; n int; v_lvl int; v_min int; v_until timestamptz; v_dur text; v_lim int := mb_setting_int('unpaid_limit', 3); a record;
begin
  if not mb_unpaid_rules_on() then return new; end if;
  select * into p from mb_profiles where id = new.customer_id for update;
  if not found then return new; end if;
  select count(*) into n from mb_bookings b
   where b.customer_id = new.customer_id and b.cancel_reason = 'Payment not completed' and b.accepted_at is not null
     and b.updated_at > greatest(now() - interval '30 days', coalesce(p.unpaid_counted_from, '-infinity'::timestamptz));
  if n < v_lim then return new; end if;
  v_lvl := (case when p.unpaid_pause_last is not null and p.unpaid_pause_last > now() - make_interval(days => mb_setting_int('unpaid_pause_reset_days', 30))
                 then p.unpaid_pause_count else 0 end) + 1;
  v_min := case v_lvl when 1 then mb_setting_int('unpaid_pause_1_min', 30) when 2 then mb_setting_int('unpaid_pause_2_min', 60)
                      else mb_setting_int('unpaid_pause_3_min', 1440) end;
  v_until := now() + make_interval(mins => v_min);
  v_dur := mb_mins_text(v_min);
  update mb_profiles set unpaid_pause_until = v_until, unpaid_pause_count = v_lvl, unpaid_pause_last = now(), unpaid_counted_from = now()
   where id = new.customer_id;
  perform mb_notify(new.customer_id, '⏸ New bookings paused',
    case v_lvl when 1 then 'We noticed ' || v_lim || ' accepted bookings were not paid. To keep things fair for our therapists, new bookings are paused for ' || v_dur || '. You can book again after that.'
               when 2 then 'This is the second time your accepted bookings were left unpaid. New bookings are paused for ' || v_dur || '.'
               else 'Your accepted bookings were left unpaid again. New bookings are paused for ' || v_dur || '. Please only request a booking when you are ready to pay.' end,
    'index.html#bookings');
  if v_lvl >= 3 then
    for a in select user_id from mb_admins loop
      perform mb_notify(a.user_id, '⚠️ Repeat unpaid customer',
        coalesce(nullif(p.full_name, ''), p.email, 'A customer') || ' (' || coalesce(nullif(p.phone, ''), 'no number') || ') has been paused ' || v_lvl
        || ' times for leaving accepted bookings unpaid. Check Admin > Customers > Repeat unpaid and block if needed.', 'admin.html#customers');
    end loop;
  end if;
  return new;
end $$;

-- the request check: an unpaid pause only stops bookings while the switch is ON
create or replace function public.mb_bookings_request()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if coalesce((select value from mb_settings where key = 'pay_after_accept'), '1') = '1' and new.status = 'awaiting_payment' and new.paid_at is null then
    new.status := 'pending';
  end if;
  if mb_unpaid_rules_on() and (select unpaid_pause_until from mb_profiles where id = new.customer_id) > now() then
    raise exception 'New bookings are paused until %. Please try again then.', mb_pause_when((select unpaid_pause_until from mb_profiles where id = new.customer_id));
  end if;
  if coalesce((select owed_amount from mb_profiles where id = new.customer_id), 0) > 0 then
    raise exception 'You have an unpaid no-show fee (₱%). Please contact support to settle it, then you can book again.', (select owed_amount from mb_profiles where id = new.customer_id)::int;
  end if;
  if (select count(*) from mb_disputes d where d.customer_id = new.customer_id and d.status = 'approved'
        and d.decided_at > greatest(now() - interval '60 days', coalesce((select noshow_cleared_at from mb_profiles where id = new.customer_id), '-infinity'::timestamptz))) >= mb_setting_int('customer_noshow_limit', 2)
     and (select max(d.decided_at) from mb_disputes d where d.customer_id = new.customer_id and d.status = 'approved') > now() - make_interval(days => mb_setting_int('noshow_pause_days', 7)) then
    raise exception 'New bookings are paused after repeated no-shows until %. Please try again then.',
      mb_pause_when((select max(d.decided_at) from mb_disputes d where d.customer_id = new.customer_id and d.status = 'approved') + make_interval(days => mb_setting_int('noshow_pause_days', 7)));
  end if;
  return new;
end $$;
revoke all on function public.mb_bookings_request() from public, anon, authenticated;

-- 3. admin customer list: two more fields -------------------------------------------------
create or replace function public.mb_admin_customers(p_search text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'id', p.id, 'full_name', p.full_name, 'phone', p.phone, 'email', p.email, 'area', p.area, 'address', p.address,
      'blocked', p.blocked,
      'paused_until', case when p.unpaid_pause_until > now() then p.unpaid_pause_until end, 'pause_count', p.unpaid_pause_count, 'owed', p.owed_amount,
      'noshows', (select count(*) from mb_disputes d where d.customer_id = p.id and d.status = 'approved' and d.decided_at > now() - interval '60 days'),
      'unpaid', (select count(*) from mb_bookings b where b.customer_id = p.id and b.cancel_reason = 'Payment not completed' and b.accepted_at is not null
                   and b.updated_at > greatest(now() - interval '30 days', coalesce(p.unpaid_counted_from, '-infinity'::timestamptz))),
      'unpaid_all', (select count(*) from mb_bookings b where b.customer_id = p.id and b.cancel_reason = 'Payment not completed' and b.accepted_at is not null),
      'created_at', p.created_at, 'terms_accepted_at', p.terms_accepted_at,
      'verified', mb_is_verified(p.id),
      'is_therapist', exists (select 1 from mb_therapists t where t.id = p.id),
      'bookings', (select count(*) from mb_bookings b where b.customer_id = p.id),
      'cancelled', (select count(*) from mb_bookings b where b.customer_id = p.id and b.status = 'cancelled' and b.cancelled_by = 'customer'))
      order by p.created_at desc), '[]')
    from (select * from mb_profiles
          where coalesce(p_search,'') = '' or full_name ilike '%'||p_search||'%' or phone ilike '%'||p_search||'%' or email ilike '%'||p_search||'%'
          order by created_at desc limit 300) p);
end $$;

revoke all on function public.mb_admin_set_blocked(uuid, boolean) from public, anon;
grant execute on function public.mb_admin_set_blocked(uuid, boolean) to authenticated;
revoke all on function public.mb_admin_customers(text) from public, anon;
grant execute on function public.mb_admin_customers(text) to authenticated;

select case when exists (select 1 from pg_tables where tablename = 'mb_blocked_phones')
             and exists (select 1 from pg_trigger where tgname = 'mb_profiles_blocked_phone')
             and exists (select 1 from pg_proc where proname = 'mb_admin_unpaid_rules')
             and (select prosrc from pg_proc where proname = 'mb_unpaid_pause_check') like '%Repeat unpaid customer%' then 1 else 0 end as ok;
