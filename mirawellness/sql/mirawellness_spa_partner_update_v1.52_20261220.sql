-- Mira Wellness v1.52: Spa Partner, stage 1 (sign-up, team, admin approval). The feature starts OFF.
-- It does not change bookings, prices or wallets. Safe to run more than once (your ON/OFF choice is kept).

insert into public.mb_settings (key, value) values ('spa_partner_on', '0') on conflict (key) do nothing;

-- 1. Tables. Nobody reads them directly, only through the functions below.
create table if not exists public.mb_spas (
  id          uuid primary key references public.mb_profiles(id) on delete cascade,   -- the owner's login
  name        text not null,
  owner_name  text not null,
  phone       text not null,
  address     text not null,
  area        text not null default '',
  docs        jsonb not null default '{}',
  status      text not null default 'pending' check (status in ('pending','approved','suspended','rejected')),
  admin_note  text not null default '',
  code        text unique,
  agreed_at   timestamptz not null default now(),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create table if not exists public.mb_spa_members (
  therapist_id uuid primary key references public.mb_therapists(id) on delete cascade,   -- one spa at a time
  spa_id       uuid not null references public.mb_spas(id) on delete cascade,
  status       text not null default 'waiting' check (status in ('waiting','active','paused')),
  fee_type     text check (fee_type in ('fixed','percent')),
  fee_value    numeric(10,2),
  agreed_at    timestamptz not null default now(),   -- when the therapist tapped I agree
  confirmed_at timestamptz
);
create index if not exists mb_spa_members_spa on public.mb_spa_members (spa_id);
alter table public.mb_spas enable row level security;
alter table public.mb_spa_members enable row level security;
revoke all on public.mb_spas, public.mb_spa_members from public, anon, authenticated;

-- 2. Main switch. Admin can still open the page while it is OFF, to look at it.
create or replace function public.mb_spa_on()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select value from mb_settings where key = 'spa_partner_on'), '0') = '1';
$$;

create or replace function public.mb_spa_login()
returns uuid language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_require_login();
begin
  if not mb_spa_on() and not mb_is_admin() then raise exception 'Spa Partner is not available right now.'; end if;
  if exists (select 1 from mb_profiles where id = v_uid and blocked) then raise exception 'Your account is blocked. Please contact support.'; end if;
  return v_uid;
end $$;

create or replace function public.mb_spa_owner()
returns uuid language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_spa_login();
begin
  if not exists (select 1 from mb_spas where id = v_uid and status = 'approved') then raise exception 'Your spa is not approved yet.'; end if;
  return v_uid;
end $$;

create or replace function public.mb_spa_new_code_text()
returns text language plpgsql volatile security definer set search_path = public as $$
declare v text; a text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
begin
  loop
    select 'SPA' || string_agg(substr(a, 1 + floor(random() * length(a))::int, 1), '') into v from generate_series(1, 6);
    exit when not exists (select 1 from mb_spas where code = v);
  end loop;
  return v;
end $$;

-- 3. Spa owner
create or replace function public.mb_my_spa()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile();
begin
  return jsonb_build_object('on', mb_spa_on(), 'allowed', mb_spa_on() or mb_is_admin(),
    'full_name', (select full_name from mb_profiles where id = v_uid), 'phone', (select phone from mb_profiles where id = v_uid),
    'unread', (select count(*) from mb_notifications where user_id = v_uid and not read),
    'spa', (select jsonb_build_object('name', s.name, 'owner_name', s.owner_name, 'phone', s.phone, 'address', s.address, 'area', s.area,
              'docs', s.docs, 'status', s.status, 'admin_note', s.admin_note, 'code', case when s.status = 'approved' then s.code end)
            from mb_spas s where s.id = v_uid));
end $$;

create or replace function public.mb_save_spa(p_name text, p_owner_name text, p_phone text, p_address text, p_area text, p_docs jsonb, p_agree boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_spa_login(); v_old mb_spas; v_docs jsonb; v_need text[] := array['business','permit','bir','ownerid','selfie','place'];
begin
  perform mb_ensure_profile();
  if length(trim(coalesce(p_name,''))) < 2 then raise exception 'Please type the name of your spa.'; end if;
  if length(trim(coalesce(p_owner_name,''))) < 2 then raise exception 'Please type the owner''s full name.'; end if;
  if length(regexp_replace(coalesce(p_phone,''), '\D', '', 'g')) < 10 then raise exception 'Please enter a valid mobile number.'; end if;
  if length(trim(coalesce(p_address,''))) < 8 then raise exception 'Please type the full address of your spa.'; end if;
  if length(p_name) > 80 or length(p_owner_name) > 80 or length(p_address) > 300 or length(p_phone) > 30 or length(coalesce(p_area,'')) > 60 then
    raise exception 'Some of the text is too long.'; end if;
  select * into v_old from mb_spas where id = v_uid for update;
  if v_old.status = 'suspended' then raise exception 'Your spa account is suspended. Please contact support.'; end if;
  if v_old.status = 'approved' then   -- name and documents were checked by admin, so they stay
    update mb_spas set phone = trim(p_phone), address = trim(p_address), area = trim(coalesce(p_area,'')), updated_at = now() where id = v_uid;
    return mb_my_spa();
  end if;
  if exists (select 1 from mb_spa_members where therapist_id = v_uid) then raise exception 'You are in a spa team. Please leave it first.'; end if;
  if not coalesce(p_agree, false) then raise exception 'Please tick the box to agree to the Spa Partner rules.'; end if;
  select coalesce(v_old.docs, '{}') || coalesce(jsonb_object_agg(e.key, e.value), '{}') into v_docs
    from jsonb_each_text(coalesce(p_docs, '{}')) e where e.key = any(v_need) and e.value <> '';
  if exists (select 1 from jsonb_each_text(v_docs) e where split_part(e.value, '/', 1) <> v_uid::text or length(e.value) > 200) then
    raise exception 'Invalid document.'; end if;
  if not v_docs ?& v_need then raise exception 'Please upload all the documents.'; end if;
  insert into mb_spas (id, name, owner_name, phone, address, area, docs)
    values (v_uid, trim(p_name), trim(p_owner_name), trim(p_phone), trim(p_address), trim(coalesce(p_area,'')), v_docs)
  on conflict (id) do update set name = excluded.name, owner_name = excluded.owner_name, phone = excluded.phone, address = excluded.address,
    area = excluded.area, docs = excluded.docs, status = 'pending', admin_note = '', agreed_at = now(), updated_at = now();
  if v_old.id is null or v_old.status = 'rejected' then
    perform mb_notify(a.user_id, 'New Spa Partner application', trim(p_name) || ' is waiting for your approval.', 'admin.html#spas') from mb_admins a;
  end if;
  return mb_my_spa();
end $$;

create or replace function public.mb_spa_team()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner();
begin
  return (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.display_name, 'photo_url', t.photo_url, 'gender', t.gender, 'area', t.area,
      'phone', p.phone, 'years', t.experience_years, 'mira_status', t.status, 'rating_avg', t.rating_avg, 'rating_count', t.rating_count,
      'nbi', t.nbi_ok and t.nbi_doc_path <> '', 'ncii', t.ncii_ok and t.cert_doc_path <> '',
      'status', m.status, 'fee_type', m.fee_type, 'fee_value', m.fee_value, 'agreed_at', m.agreed_at)
      order by case m.status when 'waiting' then 0 when 'active' then 1 else 2 end, t.display_name), '[]')
    from mb_spa_members m join mb_therapists t on t.id = m.therapist_id join mb_profiles p on p.id = t.id where m.spa_id = v_uid);
end $$;

create or replace function public.mb_spa_member(p_therapist uuid, p_action text, p_fee_type text default null, p_fee_value numeric default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner(); v_m mb_spa_members; v_spa text; v_fee text;
begin
  select * into v_m from mb_spa_members where therapist_id = p_therapist and spa_id = v_uid for update;
  if not found then raise exception 'This therapist is not in your team.'; end if;
  select name into v_spa from mb_spas where id = v_uid;
  if p_action in ('confirm', 'fee') then
    if p_fee_type is null or p_fee_type not in ('fixed','percent') or p_fee_value is null or p_fee_value < 1
       or (p_fee_type = 'percent' and p_fee_value > 100) or p_fee_value > 100000 then raise exception 'Please enter a correct service fee.'; end if;
    v_fee := case p_fee_type when 'fixed' then '₱' || trim_scale(p_fee_value) || ' for each massage' else trim_scale(p_fee_value) || '% of the massage price' end;
  end if;
  if p_action = 'confirm' then
    if v_m.status <> 'waiting' then raise exception 'This therapist is already confirmed.'; end if;
    update mb_spa_members set status = 'active', confirmed_at = now(), fee_type = p_fee_type, fee_value = p_fee_value where therapist_id = p_therapist;
    perform mb_notify(p_therapist, 'You joined ' || v_spa, 'Your service fee is ' || v_fee || '. If this is not what you agreed, talk to your spa or leave the team from your Home page.', 'therapist.html#home');
  elsif p_action = 'fee' then
    if v_m.status = 'waiting' then raise exception 'Please confirm this therapist first.'; end if;
    update mb_spa_members set fee_type = p_fee_type, fee_value = p_fee_value where therapist_id = p_therapist;
    perform mb_notify(p_therapist, 'Your service fee changed', v_spa || ' set your fee to ' || v_fee || '. If you did not agree, talk to your spa or leave the team from your Home page.', 'therapist.html#home');
  elsif p_action = 'pause' and v_m.status = 'active' then
    update mb_spa_members set status = 'paused' where therapist_id = p_therapist;
    perform mb_notify(p_therapist, 'Paused by ' || v_spa, 'You will get no new jobs from the spa for now.', 'therapist.html#home');
  elsif p_action = 'resume' and v_m.status = 'paused' then
    update mb_spa_members set status = 'active' where therapist_id = p_therapist;
    perform mb_notify(p_therapist, 'You are active again', v_spa || ' can give you jobs again.', 'therapist.html#home');
  elsif p_action = 'remove' then
    delete from mb_spa_members where therapist_id = p_therapist;
    perform mb_notify(p_therapist, 'You are no longer in ' || v_spa, 'Your Mira Wellness account and reviews stay yours.', 'therapist.html#home');
  else raise exception 'This cannot be done now. Please refresh the page.'; end if;
  return mb_spa_team();
end $$;

create or replace function public.mb_spa_new_code()
returns text language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_spa_owner(); v text := mb_spa_new_code_text();
begin
  update mb_spas set code = v, updated_at = now() where id = v_uid;
  return v;
end $$;

-- 4. Therapist: look at the invitation, agree, leave
create or replace function public.mb_spa_invite(p_code text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not mb_spa_on() and not mb_is_admin() then return null; end if;
  return (select jsonb_build_object('name', name, 'area', area) from mb_spas
          where code = upper(regexp_replace(coalesce(p_code,''), '\s', '', 'g')) and status = 'approved');
end $$;

create or replace function public.mb_my_spa_team()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_require_login();
begin
  return jsonb_build_object('on', mb_spa_on(),
    'member', (select jsonb_build_object('spa', s.name, 'phone', s.phone, 'spa_status', s.status, 'status', m.status, 'fee_type', m.fee_type, 'fee_value', m.fee_value)
               from mb_spa_members m join mb_spas s on s.id = m.spa_id where m.therapist_id = v_uid));
end $$;

create or replace function public.mb_spa_join(p_code text, p_agree boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_spa_login(); v_s mb_spas; v_t mb_therapists;
begin
  if not coalesce(p_agree, false) then raise exception 'Please tick the box to agree first.'; end if;
  select * into v_t from mb_therapists where id = v_uid;
  if not found then raise exception 'Please send your therapist application first.'; end if;
  if v_t.status = 'suspended' then raise exception 'Your therapist account is suspended. Please contact support.'; end if;
  select * into v_s from mb_spas where code = upper(regexp_replace(coalesce(p_code,''), '\s', '', 'g')) and status = 'approved';
  if not found then raise exception 'That spa code was not found.'; end if;
  if exists (select 1 from mb_spas where id = v_uid) then raise exception 'A spa owner account cannot join a spa team.'; end if;
  insert into mb_spa_members (therapist_id, spa_id) values (v_uid, v_s.id) on conflict (therapist_id) do nothing;
  if not found then raise exception 'You are already in a spa team. Please leave it first.'; end if;
  perform mb_notify(v_s.id, 'A therapist wants to join your team', v_t.display_name || ' used your code. Please confirm and set the service fee.', 'spa.html#team');
  return mb_my_spa_team();
end $$;

-- Leaving is always possible, also when the feature is OFF or the spa is suspended
create or replace function public.mb_spa_leave()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); v_spa uuid;
begin
  delete from mb_spa_members where therapist_id = v_uid returning spa_id into v_spa;
  if v_spa is not null then
    perform mb_notify(v_spa, 'A therapist left your team', coalesce((select display_name from mb_therapists where id = v_uid), 'A therapist') || ' left your team.', 'spa.html#team');
  end if;
  return mb_my_spa_team();
end $$;

-- 5. Admin
create or replace function public.mb_admin_spas()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return jsonb_build_object('on', mb_spa_on(), 'spas', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'name', s.name, 'owner_name', s.owner_name,
      'phone', s.phone, 'email', p.email, 'address', s.address, 'area', s.area, 'docs', s.docs, 'status', s.status, 'admin_note', s.admin_note,
      'code', s.code, 'agreed_at', s.agreed_at, 'created_at', s.created_at,
      'team', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.display_name, 'status', m.status, 'mira_status', t.status) order by t.display_name), '[]')
               from mb_spa_members m join mb_therapists t on t.id = m.therapist_id where m.spa_id = s.id))
      order by case s.status when 'pending' then 0 when 'approved' then 1 else 2 end, s.created_at desc), '[]')
    from mb_spas s join mb_profiles p on p.id = s.id));
end $$;

create or replace function public.mb_admin_spa_switch(p_on boolean)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  insert into mb_settings (key, value) values ('spa_partner_on', case when p_on then '1' else '0' end) on conflict (key) do update set value = excluded.value;
  return mb_spa_on();
end $$;

-- p_release = true: the therapists leave the spa and continue as individual therapists
create or replace function public.mb_admin_set_spa(p_id uuid, p_status text, p_note text default '', p_release boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_s mb_spas; r record;
begin
  perform mb_require_admin();
  select * into v_s from mb_spas where id = p_id for update;
  if not found then raise exception 'Spa not found.'; end if;
  if not ((v_s.status = 'pending' and p_status in ('approved','rejected')) or (v_s.status = 'approved' and p_status = 'suspended')
       or (v_s.status in ('suspended','rejected') and p_status = 'approved')) then raise exception 'This cannot be done now. Please refresh the page.'; end if;
  update mb_spas set status = p_status, admin_note = trim(coalesce(p_note,'')), updated_at = now(),
    code = case when p_status = 'approved' then coalesce(code, mb_spa_new_code_text()) else code end where id = p_id;
  perform mb_notify(p_id, case p_status when 'approved' then 'Your spa is approved' when 'rejected' then 'Your spa application needs changes' else 'Your spa account is suspended' end,
    case p_status when 'approved' then 'You can now invite your therapists.' else trim(coalesce(p_note,'')) end, 'spa.html#home');
  if p_status = 'suspended' then
    for r in select therapist_id from mb_spa_members where spa_id = p_id loop
      perform mb_notify(r.therapist_id, v_s.name || ' is suspended', case when p_release then 'You are no longer in this team. You can continue as an individual therapist.'
        else 'You will get no jobs from this spa for now. You can leave the team from your Home page.' end, 'therapist.html#home');
    end loop;
    if p_release then delete from mb_spa_members where spa_id = p_id; end if;
  end if;
  return mb_admin_spas();
end $$;

-- 6. Who can call what
do $$ declare f text; begin
  foreach f in array array['mb_spa_on()','mb_spa_login()','mb_spa_owner()','mb_spa_new_code_text()','mb_my_spa()','mb_save_spa(text,text,text,text,text,jsonb,boolean)',
    'mb_spa_team()','mb_spa_member(uuid,text,text,numeric)','mb_spa_new_code()','mb_spa_invite(text)','mb_my_spa_team()','mb_spa_join(text,boolean)','mb_spa_leave()',
    'mb_admin_spas()','mb_admin_spa_switch(boolean)','mb_admin_set_spa(uuid,text,text,boolean)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon, authenticated';
    if f not in ('mb_spa_login()','mb_spa_owner()','mb_spa_new_code_text()') then execute 'grant execute on function public.' || f || ' to authenticated'; end if;
  end loop;
end $$;
grant execute on function public.mb_spa_on() to anon;             -- the first screen asks if the button is shown
grant execute on function public.mb_spa_invite(text) to anon;     -- spa name on the invitation, before login

-- Check (should show ok = 1)
select case when to_regclass('public.mb_spas') is not null and to_regclass('public.mb_spa_members') is not null
             and (select value from mb_settings where key = 'spa_partner_on') in ('0','1')
             and not has_table_privilege('anon', 'public.mb_spas', 'select') and not has_table_privilege('authenticated', 'public.mb_spas', 'select')
             and has_function_privilege('authenticated', 'public.mb_save_spa(text,text,text,text,text,jsonb,boolean)', 'execute')
             and not has_function_privilege('anon', 'public.mb_admin_spas()', 'execute') then 1 else 0 end as ok;
