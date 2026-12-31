-- Mira Wellness v1.62: rewards for booking again in the app, and a private question about outside bookings.
-- Run in Supabase > SQL Editor, after v1.61. Safe to run more than once.
--  1. Customer: a voucher after every 5 completed massages.
--  2. Therapist: lower commission when the same customer books again.
--  3. Customer is asked privately: "Did your therapist ask you to book or pay outside the app?" Only Admin sees the answer.
set lock_timeout = '15s';

insert into public.mb_settings (key, value) values
  ('loyalty_on', '1'), ('loyalty_need', '5'), ('loyalty_amount', '100'), ('loyalty_days', '90'), ('loyalty_min_price', '500'),
  ('repeat_on', '1'), ('repeat_pct', '5') on conflict (key) do nothing;

-- ---------- 1. Voucher for the customer ----------
alter table public.mb_bookings add column if not exists loyalty_voucher bigint references public.mb_vouchers(id) on delete set null;
alter table public.mb_bookings add column if not exists loyalty_used boolean not null default false;
alter table public.mb_bookings add column if not exists repeat_off numeric not null default 0;

-- completed massages that count for the next voucher (not spa bookings, not very cheap ones, not the therapist's own number)
create or replace function public.mb_loyalty_ids(p_customer uuid)
returns setof bigint language sql stable security definer set search_path = public as $$
  select b.id from mb_bookings b left join mb_profiles c on c.id = b.customer_id left join mb_profiles t on t.id = b.therapist_id
  where b.customer_id = p_customer and b.status = 'completed' and b.spa_id is null and not b.loyalty_used
    and coalesce(nullif(b.list_price, 0), b.price) >= mb_setting_int('loyalty_min_price', 500)
    and not (mb_norm_phone(t.phone) <> '' and mb_norm_phone(t.phone) in (mb_norm_phone(b.contact_phone), mb_norm_phone(c.phone)))
  order by b.end_at, b.id;
$$;

create or replace function public.mb_bookings_loyalty()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_need int := greatest(1, mb_setting_int('loyalty_need', 5)); v_amt int := mb_setting_int('loyalty_amount', 100);
        v_days int := greatest(1, mb_setting_int('loyalty_days', 90)); v_min int := mb_setting_int('loyalty_min_price', 500); v_ids bigint[]; v_vid bigint; v_code text;
begin
  if new.status = 'completed' and old.status is distinct from 'completed' and new.spa_id is null and mb_setting_int('loyalty_on', 1) = 1 and v_amt > 0 then
    begin
      perform pg_advisory_xact_lock(hashtext('mb_loyalty_' || new.customer_id::text));
      select array_agg(x) into v_ids from (select x from mb_loyalty_ids(new.customer_id) x limit v_need) q;
      if coalesce(cardinality(v_ids), 0) >= v_need then
        v_code := 'THANKS' || new.id;
        insert into mb_vouchers (code, title, kind, value, min_price, ends_at, max_uses, per_user, active, only_user)
        values (v_code, 'Thank-you voucher', 'amount', v_amt, v_min, now() + make_interval(days => v_days), 1, 1, true, new.customer_id)
        on conflict do nothing returning id into v_vid;
        if v_vid is not null then
          update mb_bookings set loyalty_used = true, loyalty_voucher = v_vid where id = any(v_ids);
          perform mb_notify(new.customer_id, 'You got a ₱' || v_amt || ' voucher 🎁',
            'Thank you for ' || v_need || ' massages with Mira Wellness! Use code ' || v_code || ' on your next booking (valid ' || v_days || ' days).', 'index.html#bookings');
        end if;
      end if;
    exception when others then raise warning 'mb loyalty: %', sqlerrm;   -- a reward problem must never block a booking
    end;
  end if;
  return null;
end $$;
drop trigger if exists mb_bookings_zz_loyalty on public.mb_bookings;
create trigger mb_bookings_zz_loyalty after update of status on public.mb_bookings for each row execute function public.mb_bookings_loyalty();

-- the customer's progress and the vouchers they can use now
create or replace function public.mb_my_rewards()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); v_need int := greatest(1, mb_setting_int('loyalty_need', 5));
begin
  return jsonb_build_object('on', mb_setting_int('loyalty_on', 1) = 1 and mb_setting_int('loyalty_amount', 100) > 0, 'need', v_need,
    'have', least(v_need, (select count(*) from mb_loyalty_ids(v_uid))), 'amount', mb_setting_int('loyalty_amount', 100),
    'min_price', mb_setting_int('loyalty_min_price', 500), 'days', mb_setting_int('loyalty_days', 90),
    'vouchers', (select coalesce(jsonb_agg(jsonb_build_object('code', v.code, 'title', v.title, 'kind', v.kind, 'value', v.value, 'min_price', v.min_price, 'ends_at', v.ends_at) order by v.ends_at), '[]')
                 from mb_vouchers v where v.only_user = v_uid and v.active and (v.starts_at is null or v.starts_at <= now()) and (v.ends_at is null or v.ends_at > now())
                   and (select count(*) from mb_bookings b where b.voucher_id = v.id and mb_booking_counts(b)) < coalesce(v.max_uses, 1000000)));
end $$;

-- ---------- 2. Lower commission for a repeat customer ----------
-- how many pesos less commission (0 = no change)
create or replace function public.mb_repeat_off(p_customer uuid, p_therapist uuid, p_list numeric)
returns numeric language sql stable security definer set search_path = public as $$
  select case when mb_setting_int('repeat_on', 1) = 1 and mb_setting_int('repeat_pct', 5) < mb_setting_int('commission_pct', 20)
      and exists (select 1 from mb_bookings where customer_id = p_customer and therapist_id = p_therapist and status = 'completed' and spa_id is null)
    then greatest(0, round(coalesce(p_list, 0) * mb_setting_int('commission_pct', 20) / 100.0) - round(coalesce(p_list, 0) * mb_setting_int('repeat_pct', 5) / 100.0))
    else 0 end;
$$;

create or replace function public.mb_bookings_repeat()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_off numeric;
begin
  if new.spa_id is null and new.therapist_id is not null then   -- runs after the discount trigger, before the time charge
    v_off := mb_repeat_off(new.customer_id, new.therapist_id, coalesce(nullif(new.list_price, 0), new.price));
    if v_off > 0 then
      new.repeat_off := v_off;
      new.commission := new.commission - v_off;
      new.therapist_earning := new.therapist_earning + v_off;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists mb_bookings_zrepeat on public.mb_bookings;
create trigger mb_bookings_zrepeat before insert on public.mb_bookings for each row execute function public.mb_bookings_repeat();

create or replace function public.mb_my_repeat()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_require_login();
begin
  return jsonb_build_object('on', mb_setting_int('repeat_on', 1) = 1 and mb_setting_int('repeat_pct', 5) < mb_setting_int('commission_pct', 20),
    'pct', mb_setting_int('repeat_pct', 5), 'ids', (select coalesce(jsonb_agg(id), '[]') from mb_bookings where therapist_id = v_uid and repeat_off > 0));
end $$;

-- open requests (same as v1.48 + the lower commission for a repeat customer)
create or replace function public.mb_open_requests()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); v_pct int := mb_setting_int('commission_pct', 20);
        v_online boolean := coalesce((select value from mb_settings where key = 'online_payments'), '') in ('test','live');
begin
  return (select coalesce(jsonb_agg(mb_req_json(r) || jsonb_build_object(
             'customer_name', (select full_name from mb_profiles where id = r.customer_id), 'address', r.address, 'notes', left(r.notes, 140),
             'list_price', c.list, 'discount', c.disc, 'discount_label', c.label, 'time_surcharge', c.sur, 'time_surcharge_label', c.sur_label,
             'price', t.total, 'commission', c.comm, 'earning', t.total - c.comm, 'repeat', c.rep > 0,
             'deposit_amount', case when r.payment_method = 'cash' and v_online then least(t.total, greatest(0, mb_setting_int('deposit_amount', 0))) else 0 end
           ) order by r.start_at), '[]')
          from mb_requests r
          join lateral (select mb_req_service(r, v_uid) as sid) q on q.sid is not null
          join lateral (select mb_price_calc(r.customer_id, q.sid, r.code, null) as p, mb_surcharge_calc(r.start_at) as s) x on true
          join lateral (select mb_repeat_off(r.customer_id, v_uid, (x.p->>'list_price')::numeric) as rep) z on true
          join lateral (select (x.p->>'list_price')::numeric as list, (x.p->>'discount')::numeric as disc, x.p->>'label' as label,
                               (x.s->>'amount')::numeric as sur, x.s->>'label' as sur_label, z.rep as rep,
                               round((x.p->>'list_price')::numeric * v_pct / 100.0) - (x.p->>'discount_mira')::numeric - z.rep as comm) c on true
          join lateral (select c.list - c.disc + c.sur as total) t on true
          where r.status = 'open' and r.expires_at > now());
end $$;

-- wallet history: when a voucher is bigger than the commission, Mira pays the difference. Call it by its real name (it said "Deposit share").
do $$ declare d text := pg_get_functiondef('public.mb_bookings_wallet_after()'::regprocedure); begin
  if position('Voucher paid by Mira' in d) = 0 then
    execute replace(d, '''Deposit share · ''', '(case when coalesce(new.deposit_amount, 0) > 0 then ''Deposit share · '' else ''Voucher paid by Mira · '' end)');
  end if;
end $$;

-- ---------- 3. Private question after the massage ----------
create table if not exists public.mb_outside_answers (
  booking_id   bigint primary key references public.mb_bookings(id) on delete cascade,
  customer_id  uuid not null references auth.users(id) on delete cascade,
  therapist_id uuid not null references auth.users(id) on delete cascade,
  asked        boolean not null,
  note         text not null default '',
  created_at   timestamptz not null default now(),
  checked_at   timestamptz,
  admin_note   text not null default ''
);
alter table public.mb_outside_answers enable row level security;
revoke all on public.mb_outside_answers from public, anon, authenticated;

create or replace function public.mb_outside_answer(p_booking bigint, p_asked boolean, p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); b mb_bookings;
begin
  select * into b from mb_bookings where id = p_booking and customer_id = v_uid;
  if not found or b.status <> 'completed' then raise exception 'You can answer after the massage is completed.'; end if;
  if p_asked is null then raise exception 'Please choose Yes or No.'; end if;
  insert into mb_outside_answers (booking_id, customer_id, therapist_id, asked, note)
  values (b.id, v_uid, b.therapist_id, p_asked, case when p_asked then left(trim(coalesce(p_note, '')), 500) else '' end) on conflict (booking_id) do nothing;
  if found and p_asked then
    perform mb_notify(a.user_id, 'Asked to book outside the app 🔎', 'A customer answered "Yes" after booking #' || b.id || '. Open Reports to check it.', 'admin.html#reports') from mb_admins a;
  end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.mb_admin_outside()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return jsonb_build_object('answers', (select count(*) from mb_outside_answers), 'yes', (select count(*) from mb_outside_answers where asked),
    'list', (select coalesce(jsonb_agg(to_jsonb(q) order by q.checked, q.created_at desc), '[]') from (
      select o.booking_id, o.note, o.created_at, o.checked_at is not null as checked, o.admin_note, b.type_name, b.start_at,
             c.full_name as customer, t.display_name as therapist,
             (select count(distinct x.customer_id) from mb_outside_answers x where x.therapist_id = o.therapist_id and x.asked) as customers_yes,
             (select count(*) from mb_outside_answers x where x.therapist_id = o.therapist_id) as answers
      from mb_outside_answers o join mb_bookings b on b.id = o.booking_id left join mb_profiles c on c.id = o.customer_id left join mb_therapists t on t.id = o.therapist_id
      where o.asked order by o.checked_at is not null, o.created_at desc limit 100) q));
end $$;

create or replace function public.mb_admin_outside_check(p_booking bigint, p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  update mb_outside_answers set checked_at = now(), admin_note = left(trim(coalesce(p_note, '')), 500) where booking_id = p_booking and asked;
  if not found then raise exception 'Answer not found.'; end if;
  return jsonb_build_object('ok', true);
end $$;

-- ---------- Admin settings ----------
create or replace function public.mb_admin_save_reward(p_key text, p_value text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v text := trim(coalesce(p_value, '')); n int;
begin
  perform mb_require_admin();
  if p_key not in ('loyalty_on','loyalty_need','loyalty_amount','loyalty_days','loyalty_min_price','repeat_on','repeat_pct') then raise exception 'Unknown setting.'; end if;
  if v !~ '^\d{1,5}$' then raise exception 'Please enter a whole number.'; end if;
  n := v::int;
  if p_key in ('loyalty_on','repeat_on') and n > 1 then raise exception 'Use 1 (on) or 0 (off).'; end if;
  if p_key = 'loyalty_need' and n not between 1 and 50 then raise exception 'Please enter 1 to 50.'; end if;
  if p_key = 'loyalty_amount' and n > 1000 then raise exception 'Please enter 0 to 1000.'; end if;
  if p_key = 'loyalty_days' and n not between 1 and 365 then raise exception 'Please enter 1 to 365.'; end if;
  if p_key = 'repeat_pct' and n > 100 then raise exception 'Please enter 0 to 100.'; end if;
  insert into mb_settings (key, value) values (p_key, v) on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('ok', true);
end $$;

-- ---------- Who may call what ----------
revoke all on function public.mb_loyalty_ids(uuid), public.mb_bookings_loyalty(), public.mb_repeat_off(uuid, uuid, numeric), public.mb_bookings_repeat() from public, anon, authenticated;
revoke all on function public.mb_my_rewards(), public.mb_my_repeat(), public.mb_open_requests(), public.mb_outside_answer(bigint, boolean, text),
  public.mb_admin_outside(), public.mb_admin_outside_check(bigint, text), public.mb_admin_save_reward(text, text) from public, anon;
grant execute on function public.mb_my_rewards(), public.mb_my_repeat(), public.mb_open_requests(), public.mb_outside_answer(bigint, boolean, text),
  public.mb_admin_outside(), public.mb_admin_outside_check(bigint, text), public.mb_admin_save_reward(text, text) to authenticated;

-- Check (should show ok = 1)
select case when to_regclass('public.mb_outside_answers') is not null
             and (select count(*) from pg_trigger where tgname in ('mb_bookings_zz_loyalty','mb_bookings_zrepeat')) = 2
             and (select count(*) from pg_proc where proname in ('mb_my_rewards','mb_my_repeat','mb_outside_answer','mb_admin_outside','mb_admin_outside_check','mb_admin_save_reward')) = 6
             and pg_get_functiondef('public.mb_bookings_wallet_after()'::regprocedure) like '%Voucher paid by Mira%' then 1 else 0 end as ok;
