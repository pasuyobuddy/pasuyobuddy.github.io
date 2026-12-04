-- =====================================================================
-- Mira Wellness - app tester sign-ups v1.31 (2026-12-05)
-- A public page (tester.html) lets people register to test the Android app.
-- Admin sees the list in Settings > Testers and can copy all emails.
-- How to run: Supabase > SQL Editor > New query > paste ALL > Run. Safe to run again. ok = 1.
-- =====================================================================

create table if not exists public.mb_testers (
  id         bigserial primary key,
  name       text not null,
  email      text not null,
  phone      text not null default '',
  device     text not null default '',
  status     text not null default 'new' check (status in ('new','added','removed')),
  created_at timestamptz not null default now()
);
create unique index if not exists mb_testers_email_uq on public.mb_testers (lower(email));
alter table public.mb_testers enable row level security;

-- anyone can register (no login). The same email twice just says OK.
create or replace function public.mb_tester_signup(p_name text, p_email text, p_phone text default '', p_device text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_name text := trim(coalesce(p_name, '')); v_email text := lower(trim(coalesce(p_email, '')));
begin
  if length(v_name) < 2 or length(v_name) > 80 then raise exception 'Please type your name.'; end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(v_email) > 120 then raise exception 'Please type a valid email address.'; end if;
  if (select count(*) from mb_testers) >= 500 then raise exception 'Sign-ups are full right now. Thank you!'; end if;
  insert into mb_testers (name, email, phone, device)
  values (v_name, v_email, left(trim(coalesce(p_phone, '')), 30), left(trim(coalesce(p_device, '')), 60))
  on conflict (lower(email)) do nothing;
  if found then
    perform mb_notify(a.user_id, 'New app tester 🧪', v_name || ' (' || v_email || ') wants to test the app. Add them to the Google Play testers list.', 'admin.html#settings') from mb_admins a;
  end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.mb_admin_testers()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'email', email, 'phone', phone, 'device', device,
            'status', status, 'created_at', created_at) order by id desc), '[]') from mb_testers where status <> 'removed');
end $$;

create or replace function public.mb_admin_tester_action(p_id bigint, p_action text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  if p_action = 'added' then update mb_testers set status = 'added' where id = p_id;
  elsif p_action = 'new' then update mb_testers set status = 'new' where id = p_id;
  elsif p_action = 'remove' then update mb_testers set status = 'removed' where id = p_id;
  else raise exception 'Unknown action.'; end if;
  return mb_admin_testers();
end $$;

revoke all on function public.mb_tester_signup(text, text, text, text) from public;
revoke all on function public.mb_admin_testers() from public, anon;
revoke all on function public.mb_admin_tester_action(bigint, text) from public, anon;
grant execute on function public.mb_tester_signup(text, text, text, text) to anon, authenticated;
grant execute on function public.mb_admin_testers() to authenticated;
grant execute on function public.mb_admin_tester_action(bigint, text) to authenticated;

select case when to_regclass('public.mb_testers') is not null and exists (select 1 from pg_proc where proname = 'mb_tester_signup') then 1 else 0 end as ok;
