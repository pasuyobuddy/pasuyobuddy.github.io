-- Mira Wellness v1.61: protection against scam bookings, and wallet top-up by GCash that Admin checks by hand.
-- Safe to run more than once.

-- ---------- 1. Scam protection ----------
-- New customers (no completed booking yet): only this many cash bookings at a time. 0 = no limit.
insert into public.mb_settings (key, value) values ('new_customer_limit', '1') on conflict (key) do nothing;

create or replace function public.mb_cash_guard(p_customer uuid, p_phone text, p_skip_limit boolean)
returns void language plpgsql security definer set search_path = public as $$
declare v_lim int := mb_setting_int('new_customer_limit', 1); v_phone text := mb_norm_phone(p_phone); n int;
begin
  if v_phone <> '' and exists (select 1 from mb_blocked_phones where phone = v_phone) then
    raise exception 'This mobile number cannot make bookings. Please contact support.';
  end if;
  if v_phone <> '' and exists (select 1 from mb_profiles where id <> p_customer and owed_amount > 0 and mb_norm_phone(phone) = v_phone) then
    raise exception 'This mobile number has an unpaid no-show fee. Please contact support to settle it, then you can book again.';
  end if;
  if p_skip_limit or v_lim <= 0 or mb_is_verified(p_customer) then return; end if;
  perform pg_advisory_xact_lock(hashtext('mb_guard_' || coalesce(nullif(v_phone, ''), p_customer::text)));
  select (select count(*) from mb_bookings b where mb_booking_active(b.status, b.created_at) and b.end_at > now() - interval '12 hours'
            and (b.customer_id = p_customer or (v_phone <> '' and mb_norm_phone(b.contact_phone) = v_phone)))
       + (select count(*) from mb_requests r where r.status = 'open' and r.expires_at > now()
            and (r.customer_id = p_customer or (v_phone <> '' and mb_norm_phone(r.contact_phone) = v_phone)))
    into n;
  if n >= v_lim then
    raise exception 'New customers can have % booking at a time. After your first massage is completed, you can book more.', v_lim;
  end if;
end $$;
revoke all on function public.mb_cash_guard(uuid, text, boolean) from public, anon, authenticated;

create or replace function public.mb_bookings_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.payment_method = 'cash' and coalesce(new.deposit_amount, 0) = 0 then
    -- a therapist is taking an open request: that request was already checked
    perform mb_cash_guard(new.customer_id, new.contact_phone, coalesce(current_setting('mb.taking', true), '') = '1');
  end if;
  return new;
end $$;
revoke all on function public.mb_bookings_guard() from public, anon, authenticated;
drop trigger if exists mb_bookings_guard on public.mb_bookings;
create trigger mb_bookings_guard before insert on public.mb_bookings for each row execute function public.mb_bookings_guard();

create or replace function public.mb_requests_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.payment_method = 'cash' and coalesce((mb_public_settings()->>'deposit_amount')::numeric, 0) = 0 then
    perform mb_cash_guard(new.customer_id, new.contact_phone, false);
  end if;
  return new;
end $$;
revoke all on function public.mb_requests_guard() from public, anon, authenticated;
drop trigger if exists mb_requests_guard on public.mb_requests;
create trigger mb_requests_guard before insert on public.mb_requests for each row execute function public.mb_requests_guard();

-- What the therapist may know about the customer: completed bookings and confirmed no-shows (numbers only).
create or replace function public.mb_customer_trust()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist();
begin
  return jsonb_build_object(
    'bookings', (select coalesce(jsonb_object_agg(b.id, jsonb_build_object(
        'done', (select count(*) from mb_bookings x where x.customer_id = b.customer_id and x.status = 'completed'),
        'noshow', (select count(*) from mb_disputes d where d.customer_id = b.customer_id and d.status = 'approved'))), '{}')
      from mb_bookings b where b.therapist_id = v_uid and b.status in ('pending','awaiting_payment','confirmed','on_the_way')),
    'requests', (select coalesce(jsonb_object_agg(r.id, jsonb_build_object(
        'done', (select count(*) from mb_bookings x where x.customer_id = r.customer_id and x.status = 'completed'),
        'noshow', (select count(*) from mb_disputes d where d.customer_id = r.customer_id and d.status = 'approved'))), '{}')
      from mb_requests r where r.status = 'open' and r.expires_at > now() and mb_req_service(r, v_uid) is not null));
end $$;
revoke all on function public.mb_customer_trust() from public, anon;
grant execute on function public.mb_customer_trust() to authenticated;

-- ---------- 2. Wallet top-up by GCash, checked by Admin ----------
create table if not exists public.mb_topup_claims (
  id           bigserial primary key,
  therapist_id uuid not null references public.mb_therapists(id) on delete cascade,
  amount       numeric(10,2) not null check (amount > 0),
  reference    text not null,
  status       text not null default 'waiting' check (status in ('waiting','added','rejected')),
  note         text not null default '',
  created_at   timestamptz not null default now(),
  done_at      timestamptz,
  done_by      uuid
);
alter table public.mb_topup_claims enable row level security;
revoke all on public.mb_topup_claims from public, anon, authenticated;
-- one GCash reference number can be used only once
create unique index if not exists mb_topup_claims_ref on public.mb_topup_claims (reference) where status <> 'rejected';
create index if not exists mb_topup_claims_therapist on public.mb_topup_claims (therapist_id, created_at desc);

create or replace function public.mb_topup_info()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); v_num text := coalesce((select value from mb_settings where key = 'topup_gcash_number'), '');
begin
  if not exists (select 1 from mb_therapists where id = v_uid and status = 'approved') then v_num := ''; end if;
  return jsonb_build_object('on', v_num <> '', 'number', v_num,
    'name', case when v_num <> '' then coalesce((select value from mb_settings where key = 'topup_gcash_name'), '') else '' end,
    'min', mb_setting_int('topup_min', 100), 'max', mb_setting_int('topup_max', 10000),
    'claims', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'amount', amount, 'reference', reference, 'status', status, 'note', note, 'created_at', created_at) order by id desc), '[]')
               from (select * from mb_topup_claims where therapist_id = v_uid order by id desc limit 5) x));
end $$;
revoke all on function public.mb_topup_info() from public, anon;
grant execute on function public.mb_topup_info() to authenticated;

create or replace function public.mb_topup_claim(p_amount numeric, p_reference text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); v_ref text := regexp_replace(coalesce(p_reference, ''), '\D', '', 'g'); v_min int := mb_setting_int('topup_min', 100); v_max int := mb_setting_int('topup_max', 10000); v_name text;
begin
  select display_name into v_name from mb_therapists where id = v_uid and status = 'approved';
  if not found then raise exception 'Your account must be approved first.'; end if;
  if coalesce((select value from mb_settings where key = 'topup_gcash_number'), '') = '' then raise exception 'GCash top-up is not open yet.'; end if;
  if p_amount is null or p_amount <> round(p_amount) or p_amount < v_min or p_amount > v_max then
    raise exception 'Top-up must be ₱% to ₱% (whole pesos).', v_min, v_max;
  end if;
  if length(v_ref) not between 8 and 20 then raise exception 'Please enter the GCash reference number from your receipt (numbers only).'; end if;
  perform pg_advisory_xact_lock(hashtext('mb_claim_' || v_uid::text));
  if (select count(*) from mb_topup_claims where therapist_id = v_uid and status = 'waiting') >= 3 then
    raise exception 'You have 3 top-ups waiting. Please wait until Mira Wellness checks them.';
  end if;
  begin
    insert into mb_topup_claims (therapist_id, amount, reference) values (v_uid, p_amount, v_ref);
  exception when unique_violation then raise exception 'This reference number was already sent.';
  end;
  perform mb_notify(a.user_id, '💙 Top-up to check', coalesce(v_name, 'A therapist') || ' says they sent ₱' || to_char(p_amount, 'FM999,999') || ' (ref ' || v_ref || '). Check your own GCash first, then open Admin > Money.', 'admin.html#money')
    from mb_admins a;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.mb_topup_claim(numeric, text) from public, anon;
grant execute on function public.mb_topup_claim(numeric, text) to authenticated;

create or replace function public.mb_admin_topup_claims()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return jsonb_build_object('number', coalesce((select value from mb_settings where key = 'topup_gcash_number'), ''),
    'name', coalesce((select value from mb_settings where key = 'topup_gcash_name'), ''),
    'claims', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'therapist', t.display_name, 'amount', c.amount, 'reference', c.reference, 'status', c.status,
                  'note', c.note, 'created_at', c.created_at) order by (c.status = 'waiting') desc, c.id desc), '[]')
               from (select * from mb_topup_claims order by (status = 'waiting') desc, id desc limit 40) c join mb_therapists t on t.id = c.therapist_id));
end $$;
revoke all on function public.mb_admin_topup_claims() from public, anon;
grant execute on function public.mb_admin_topup_claims() to authenticated;

create or replace function public.mb_admin_topup_gcash(p_number text, p_name text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_num text := regexp_replace(coalesce(p_number, ''), '\D', '', 'g');
begin
  perform mb_require_admin();
  if v_num <> '' then
    if v_num ~ '^63\d{10}$' then v_num := '0' || substr(v_num, 3); end if;
    if v_num !~ '^09\d{9}$' then raise exception 'Enter a Philippine GCash number like 0917 123 4567 (or leave it empty to turn this off).'; end if;
    if length(trim(coalesce(p_name, ''))) < 2 then raise exception 'Enter the name on the GCash account, so therapists can check it.'; end if;
  end if;
  insert into mb_settings (key, value) values ('topup_gcash_number', v_num), ('topup_gcash_name', case when v_num = '' then '' else left(trim(p_name), 60) end)
    on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.mb_admin_topup_gcash(text, text) from public, anon;
grant execute on function public.mb_admin_topup_gcash(text, text) to authenticated;

create or replace function public.mb_admin_topup_decide(p_id bigint, p_add boolean, p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_admin(); c mb_topup_claims; v_id bigint;
begin
  select * into c from mb_topup_claims where id = p_id for update;
  if not found or c.status <> 'waiting' then raise exception 'This top-up was already decided.'; end if;
  if coalesce(p_add, false) then
    insert into mb_topups (therapist_id, amount, status, paid_at) values (c.therapist_id, c.amount, 'paid', now()) returning id into v_id;
    perform mb_wallet_move(c.therapist_id, 'topup', c.amount, 0, null, v_id, 'GCash ref ' || c.reference, v_uid);
    update mb_topup_claims set status = 'added', done_at = now(), done_by = v_uid where id = c.id;
    perform mb_notify(c.therapist_id, 'Top-up received ✅', '₱' || to_char(c.amount, 'FM999,999') || ' was added to your wallet.', 'therapist.html#earnings');
  else
    if length(trim(coalesce(p_note, ''))) < 3 then raise exception 'Please write a short reason (the therapist sees it).'; end if;
    update mb_topup_claims set status = 'rejected', note = left(trim(p_note), 200), done_at = now(), done_by = v_uid where id = c.id;
    perform mb_notify(c.therapist_id, 'Top-up not added', '₱' || to_char(c.amount, 'FM999,999') || ' (ref ' || c.reference || '): ' || left(trim(p_note), 200), 'therapist.html#earnings');
  end if;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.mb_admin_topup_decide(bigint, boolean, text) from public, anon;
grant execute on function public.mb_admin_topup_decide(bigint, boolean, text) to authenticated;

select case when to_regclass('public.mb_topup_claims') is not null
             and (select count(*) from pg_trigger where tgname in ('mb_bookings_guard','mb_requests_guard')) = 2
             and to_regprocedure('public.mb_admin_topup_decide(bigint,boolean,text)') is not null
             and to_regprocedure('public.mb_customer_trust()') is not null then 1 else 0 end as ok;
