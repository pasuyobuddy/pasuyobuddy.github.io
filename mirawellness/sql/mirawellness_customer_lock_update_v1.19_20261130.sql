-- =====================================================================
-- Mira Wellness - verified customer details + booking places v1.19 (2026-11-30)
--
-- What it does:
--   * A customer is VERIFIED after their first completed massage.
--   * Verified customers can no longer change their name, mobile number,
--     permanent (home) address or city. They send a change request and
--     the admin approves or rejects it.
--   * The permanent address is separate from the booking address:
--     a booking can go to any address (office, hotel...), but it no longer
--     overwrites the permanent address.
--   * Verified customers' bookings always use their verified mobile number.
--   * Favorite places: customers save addresses they book often.
--   * Admin: change requests list, approve / reject, edit a customer.
--
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- =====================================================================

-- 1. Verified = has a completed booking as customer --------------------------
create or replace function public.mb_is_verified(p_user uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from mb_bookings where customer_id = p_user and status = 'completed');
$$;

-- 2. Lock on the profile (works for every way the row is updated) ------------
--    mb.profile_edit = 'self'  -> mb_save_profile (checked there)
--    mb.profile_edit = 'admin' -> admin approve / edit (admins only)
--    anything else (e.g. a booking): the permanent address is only filled when empty,
--    and a verified customer's name / mobile are kept.
create or replace function public.mb_profiles_lock()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_mode text := coalesce(current_setting('mb.profile_edit', true), '');
        v_ver boolean;
begin
  if v_mode = 'admin' and mb_is_admin() then return new; end if;
  v_ver := mb_is_verified(old.id);
  if v_mode = 'self' and not v_ver then return new; end if;
  if old.address <> '' then new.address := old.address; end if;
  if old.area <> '' then new.area := old.area; end if;
  if v_ver then
    if old.full_name <> '' then new.full_name := old.full_name; end if;
    if old.phone <> '' then new.phone := old.phone; end if;
  end if;
  return new;
end $$;
drop trigger if exists mb_profiles_lock on public.mb_profiles;
create trigger mb_profiles_lock before update on public.mb_profiles
  for each row execute function public.mb_profiles_lock();

-- 3. Verified customers' bookings use the verified mobile number --------------
create or replace function public.mb_bookings_verified_phone()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_phone text;
begin
  if mb_is_verified(new.customer_id) then
    select phone into v_phone from mb_profiles where id = new.customer_id;
    if coalesce(v_phone, '') <> '' then new.contact_phone := v_phone; end if;
  end if;
  return new;
end $$;
drop trigger if exists mb_bookings_verified_phone on public.mb_bookings;
create trigger mb_bookings_verified_phone before insert on public.mb_bookings
  for each row execute function public.mb_bookings_verified_phone();

-- 4. Change requests -----------------------------------------------------------
create table if not exists public.mb_change_requests (
  id          bigserial primary key,
  user_id     uuid not null references public.mb_profiles(id) on delete cascade,
  full_name   text not null default '',
  phone       text not null default '',
  address     text not null default '',
  area        text not null default '',
  reason      text not null default '',
  status      text not null default 'pending' check (status in ('pending','approved','rejected','cancelled')),
  admin_note  text not null default '',
  created_at  timestamptz not null default now(),
  decided_at  timestamptz
);
alter table public.mb_change_requests enable row level security;
revoke all on public.mb_change_requests from public, anon, authenticated;

-- 5. Favorite places -----------------------------------------------------------
create table if not exists public.mb_places (
  id          bigserial primary key,
  user_id     uuid not null references public.mb_profiles(id) on delete cascade,
  label       text not null default '',
  address     text not null,
  area        text not null default '',
  created_at  timestamptz not null default now()
);
create index if not exists mb_places_user on public.mb_places(user_id);
alter table public.mb_places enable row level security;
revoke all on public.mb_places from public, anon, authenticated;

-- 6. mb_me: adds verified + the pending change request (rest same as v1.12) ---
create or replace function public.mb_me()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile();
begin
  update mb_profiles p set terms_accepted_at = now(), terms_version = '2026-11-22'
   where p.id = v_uid and p.terms_accepted_at is null
     and exists (select 1 from auth.users u where u.id = v_uid and u.raw_user_meta_data->>'terms_accepted' = 'true');
  return (select jsonb_build_object(
      'id', p.id, 'full_name', p.full_name, 'phone', p.phone, 'email', p.email,
      'address', p.address, 'area', p.area, 'blocked', p.blocked,
      'is_admin', mb_is_admin(),
      'terms_accepted', p.terms_accepted_at is not null, 'terms_accepted_at', p.terms_accepted_at,
      'therapist_status', (select status from mb_therapists where id = p.id),
      'verified', mb_is_verified(p.id),
      'change_request', (select jsonb_build_object('id', r.id, 'full_name', r.full_name, 'phone', r.phone,
                                'address', r.address, 'area', r.area, 'status', r.status,
                                'admin_note', r.admin_note, 'created_at', r.created_at)
                         from mb_change_requests r where r.user_id = p.id
                           and (r.status = 'pending' or r.decided_at > now() - interval '7 days')
                         order by r.id desc limit 1),
      'unread', (select count(*) from mb_notifications n where n.user_id = p.id and not n.read))
    from mb_profiles p where p.id = v_uid);
end $$;

-- 7. Save profile: refused once verified -----------------------------------------
create or replace function public.mb_save_profile(p_name text, p_phone text, p_address text default null, p_area text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile(); v_p mb_profiles;
begin
  if length(trim(coalesce(p_name,''))) < 2 then raise exception 'Please enter your name.'; end if;
  if length(regexp_replace(coalesce(p_phone,''), '\D', '', 'g')) < 10 then raise exception 'Please enter a valid mobile number.'; end if;
  select * into v_p from mb_profiles where id = v_uid;
  if mb_is_verified(v_uid) and (
       (v_p.full_name <> '' and v_p.full_name <> left(trim(p_name), 80)) or
       (v_p.phone <> '' and v_p.phone <> left(trim(p_phone), 20)) or
       (p_address is not null and v_p.address <> '' and v_p.address <> left(trim(p_address), 300)) or
       (p_area is not null and v_p.area <> '' and v_p.area <> left(trim(p_area), 60))) then
    raise exception 'Your details are verified and locked. Tap "Request change" to ask the admin to update them.';
  end if;
  perform set_config('mb.profile_edit', 'self', true);
  update mb_profiles set
    full_name = left(trim(p_name), 80),
    phone     = left(trim(p_phone), 20),
    address   = coalesce(left(trim(p_address), 300), address),
    area      = coalesce(left(trim(p_area), 60), area)
  where id = v_uid;
  perform set_config('mb.profile_edit', '', true);
  return mb_me();
end $$;

-- 8. Customer asks the admin to change their details --------------------------------
create or replace function public.mb_request_details_change(p_name text, p_phone text, p_address text, p_area text, p_reason text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile(); v_name text;
begin
  if length(trim(coalesce(p_name,''))) < 2 then raise exception 'Please enter your name.'; end if;
  if length(regexp_replace(coalesce(p_phone,''), '\D', '', 'g')) < 10 then raise exception 'Please enter a valid mobile number.'; end if;
  if length(trim(coalesce(p_address,''))) < 8 then raise exception 'Please enter your full address.'; end if;
  if coalesce(p_area,'') = '' then raise exception 'Please choose your city.'; end if;
  if length(trim(coalesce(p_reason,''))) < 3 then raise exception 'Please tell us why (e.g. "I moved house").'; end if;
  update mb_change_requests set status = 'cancelled', decided_at = now() where user_id = v_uid and status = 'pending';
  insert into mb_change_requests (user_id, full_name, phone, address, area, reason)
  values (v_uid, left(trim(p_name),80), left(trim(p_phone),20), left(trim(p_address),300), left(p_area,60), left(trim(p_reason),300));
  select full_name into v_name from mb_profiles where id = v_uid;
  perform mb_notify(a.user_id, 'Details change request',
    coalesce(nullif(v_name,''),'A customer') || ' asks to change their details: ' || left(trim(p_reason),120),
    'admin.html#customers') from mb_admins a;
  return mb_me();
end $$;

create or replace function public.mb_cancel_details_change()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile();
begin
  update mb_change_requests set status = 'cancelled', decided_at = now() where user_id = v_uid and status = 'pending';
  return mb_me();
end $$;

-- 9. Favorite places -----------------------------------------------------------------
create or replace function public.mb_my_places()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile();
begin
  return (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'label', label, 'address', address, 'area', area) order by id), '[]')
          from mb_places where user_id = v_uid);
end $$;

create or replace function public.mb_save_place(p_label text, p_address text, p_area text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile();
begin
  if length(trim(coalesce(p_address,''))) < 8 then raise exception 'Please enter the full address.'; end if;
  if coalesce(p_area,'') = '' then raise exception 'Please choose the city.'; end if;
  if (select count(*) from mb_places where user_id = v_uid) >= 10 then raise exception 'You can save up to 10 places. Please delete one first.'; end if;
  if not exists (select 1 from mb_places where user_id = v_uid and address = left(trim(p_address),300) and area = left(p_area,60)) then
    insert into mb_places (user_id, label, address, area)
    values (v_uid, left(coalesce(nullif(trim(p_label),''), 'Favorite place'), 40), left(trim(p_address),300), left(p_area,60));
  end if;
  return mb_my_places();
end $$;

create or replace function public.mb_delete_place(p_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile();
begin
  delete from mb_places where id = p_id and user_id = v_uid;
  return mb_my_places();
end $$;

-- 10. Admin: change requests + edit a customer ---------------------------------------------
create or replace function public.mb_admin_change_requests()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'id', r.id, 'user_id', r.user_id, 'status', r.status, 'reason', r.reason, 'created_at', r.created_at,
      'admin_note', r.admin_note,
      'new', jsonb_build_object('full_name', r.full_name, 'phone', r.phone, 'address', r.address, 'area', r.area),
      'old', jsonb_build_object('full_name', p.full_name, 'phone', p.phone, 'address', p.address, 'area', p.area, 'email', p.email))
      order by (r.status = 'pending') desc, r.id desc), '[]')
    from (select * from mb_change_requests
          where status = 'pending' or decided_at > now() - interval '30 days'
          order by id desc limit 100) r
    join mb_profiles p on p.id = r.user_id);
end $$;

create or replace function public.mb_admin_decide_change(p_id bigint, p_approve boolean, p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare r mb_change_requests;
begin
  perform mb_require_admin();
  select * into r from mb_change_requests where id = p_id for update;
  if not found or r.status <> 'pending' then raise exception 'This request was already handled.'; end if;
  if p_approve then
    perform set_config('mb.profile_edit', 'admin', true);
    update mb_profiles set full_name = r.full_name, phone = r.phone, address = r.address, area = r.area where id = r.user_id;
    perform set_config('mb.profile_edit', '', true);
  end if;
  update mb_change_requests set status = case when p_approve then 'approved' else 'rejected' end,
         admin_note = left(coalesce(p_note,''),300), decided_at = now() where id = p_id;
  perform mb_notify(r.user_id,
    case when p_approve then 'Your details were updated ✅' else 'Details change not approved' end,
    case when p_approve then 'Your new details are saved.' else coalesce(nullif(trim(p_note),''), 'Please contact support for help.') end,
    'index.html#account');
  return mb_admin_change_requests();
end $$;

create or replace function public.mb_admin_edit_customer(p_user uuid, p_name text, p_phone text, p_address text, p_area text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  if length(trim(coalesce(p_name,''))) < 2 then raise exception 'Please enter the name.'; end if;
  if length(regexp_replace(coalesce(p_phone,''), '\D', '', 'g')) < 10 then raise exception 'Please enter a valid mobile number.'; end if;
  perform set_config('mb.profile_edit', 'admin', true);
  update mb_profiles set full_name = left(trim(p_name),80), phone = left(trim(p_phone),20),
         address = left(trim(coalesce(p_address,'')),300), area = left(coalesce(p_area,''),60)
  where id = p_user;
  perform set_config('mb.profile_edit', '', true);
  if not found then raise exception 'Customer not found.'; end if;
  return jsonb_build_object('ok', true);
end $$;

-- 11. Admin customers list: adds address, city and verified (rest same as v1.12) ---
create or replace function public.mb_admin_customers(p_search text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'id', p.id, 'full_name', p.full_name, 'phone', p.phone, 'email', p.email, 'area', p.area, 'address', p.address,
      'blocked', p.blocked, 'created_at', p.created_at, 'terms_accepted_at', p.terms_accepted_at,
      'verified', mb_is_verified(p.id),
      'is_therapist', exists (select 1 from mb_therapists t where t.id = p.id),
      'bookings', (select count(*) from mb_bookings b where b.customer_id = p.id),
      'cancelled', (select count(*) from mb_bookings b where b.customer_id = p.id and b.status = 'cancelled' and b.cancelled_by = 'customer'))
      order by p.created_at desc), '[]')
    from (select * from mb_profiles
          where coalesce(p_search,'') = '' or full_name ilike '%'||p_search||'%' or phone ilike '%'||p_search||'%' or email ilike '%'||p_search||'%'
          order by created_at desc limit 300) p);
end $$;

-- 12. Permissions ------------------------------------------------------------------
revoke all on function public.mb_is_verified(uuid) from public, anon, authenticated;
revoke all on function public.mb_profiles_lock() from public, anon, authenticated;
revoke all on function public.mb_bookings_verified_phone() from public, anon, authenticated;
revoke all on function public.mb_me() from public, anon;
grant execute on function public.mb_me() to authenticated;
revoke all on function public.mb_save_profile(text, text, text, text) from public, anon;
grant execute on function public.mb_save_profile(text, text, text, text) to authenticated;
revoke all on function public.mb_request_details_change(text, text, text, text, text) from public, anon;
grant execute on function public.mb_request_details_change(text, text, text, text, text) to authenticated;
revoke all on function public.mb_cancel_details_change() from public, anon;
grant execute on function public.mb_cancel_details_change() to authenticated;
revoke all on function public.mb_my_places() from public, anon;
grant execute on function public.mb_my_places() to authenticated;
revoke all on function public.mb_save_place(text, text, text) from public, anon;
grant execute on function public.mb_save_place(text, text, text) to authenticated;
revoke all on function public.mb_delete_place(bigint) from public, anon;
grant execute on function public.mb_delete_place(bigint) to authenticated;
revoke all on function public.mb_admin_change_requests() from public, anon;
grant execute on function public.mb_admin_change_requests() to authenticated;
revoke all on function public.mb_admin_decide_change(bigint, boolean, text) from public, anon;
grant execute on function public.mb_admin_decide_change(bigint, boolean, text) to authenticated;
revoke all on function public.mb_admin_edit_customer(uuid, text, text, text, text) from public, anon;
grant execute on function public.mb_admin_edit_customer(uuid, text, text, text, text) to authenticated;
revoke all on function public.mb_admin_customers(text) from public, anon;
grant execute on function public.mb_admin_customers(text) to authenticated;

select case when exists (select 1 from pg_trigger where tgname = 'mb_profiles_lock')
             and exists (select 1 from pg_proc where proname = 'mb_request_details_change')
             and exists (select 1 from pg_proc where proname = 'mb_save_place') then 1 else 0 end as ok;
