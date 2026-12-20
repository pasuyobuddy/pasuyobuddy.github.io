-- Mira Wellness v1.55: "Report a problem" for customers and therapists, and a Reports list in Admin.
-- Needs v1.54. Safe to run more than once.
set lock_timeout = '15s';

-- 1. Table (nobody can read it directly, only through the functions below)
create table if not exists public.mb_reports (
  id          bigserial primary key,
  booking_id  bigint references public.mb_bookings(id) on delete set null,
  reporter_id uuid references public.mb_profiles(id) on delete set null,
  role        text not null check (role in ('customer','therapist')),
  reason      text not null,
  details     text not null,
  status      text not null default 'open' check (status in ('open','solved')),
  reply       text not null default '',
  created_at  timestamptz not null default now(),
  replied_at  timestamptz,
  done_at     timestamptz,
  done_by     uuid
);
create index if not exists mb_reports_who on public.mb_reports (reporter_id, id desc);
create index if not exists mb_reports_status on public.mb_reports (status, id desc);
alter table public.mb_reports enable row level security;
revoke all on public.mb_reports from public, anon, authenticated;

-- 2. Send a report. With a booking, the person must be its customer or its therapist.
create or replace function public.mb_report_problem(p_reason text, p_details text, p_booking bigint default null, p_role text default 'customer')
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login(); b mb_bookings; v_role text; v_name text; v_id bigint;
        v_reason text := left(trim(coalesce(p_reason, '')), 80); v_details text := left(trim(coalesce(p_details, '')), 1000);
begin
  if v_reason = '' then raise exception 'Please choose what happened.'; end if;
  if length(v_details) < 10 then raise exception 'Please tell us a little more (10 letters or more).'; end if;
  perform 1 from mb_profiles where id = v_uid for update;   -- one at a time for each person
  if not found then raise exception 'Please complete your profile first.'; end if;
  if p_booking is not null then
    select * into b from mb_bookings where id = p_booking and v_uid in (customer_id, therapist_id);
    if not found then raise exception 'Booking not found.'; end if;
    if b.status in ('pending','awaiting_payment','declined') then raise exception 'You can report a problem after the booking is confirmed.'; end if;
    v_role := case when b.customer_id = v_uid then 'customer' else 'therapist' end;
    if exists (select 1 from mb_reports where booking_id = b.id and reporter_id = v_uid and status = 'open') then
      raise exception 'You already sent a report for this booking. We are checking it.'; end if;
  else
    v_role := case when p_role = 'therapist' and exists (select 1 from mb_therapists where id = v_uid) then 'therapist' else 'customer' end;
  end if;
  if (select count(*) from mb_reports where reporter_id = v_uid and status = 'open') >= 5 then
    raise exception 'You already have 5 open reports. Please wait for our answer.'; end if;
  insert into mb_reports (booking_id, reporter_id, role, reason, details) values (b.id, v_uid, v_role, v_reason, v_details) returning id into v_id;
  select case when v_role = 'therapist' then (select display_name from mb_therapists where id = v_uid) else full_name end into v_name from mb_profiles where id = v_uid;
  perform mb_notify(a.user_id, '⚠️ New problem report', initcap(v_role) || ' ' || coalesce(nullif(v_name, ''), '(no name)') || ': ' || v_reason
    || case when b.id is null then '' else ' · booking #' || b.id end, 'admin.html#reports') from mb_admins a;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;

-- 3. My own reports and the answers
create or replace function public.mb_my_reports(p_booking bigint default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_login();
begin
  return coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'booking_id', r.booking_id, 'reason', r.reason, 'details', r.details, 'status', r.status,
      'reply', r.reply, 'created_at', r.created_at) order by r.id desc)
    from (select * from mb_reports where reporter_id = v_uid and (p_booking is null or booking_id = p_booking) order by id desc limit 20) r), '[]'::jsonb);
end $$;

-- 4. Admin: all open reports (oldest first) and the last 50 solved ones
create or replace function public.mb_admin_reports()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'role', r.role, 'reason', r.reason, 'details', r.details, 'status', r.status, 'reply', r.reply,
      'created_at', r.created_at, 'due_at', r.created_at + interval '7 days', 'done_at', r.done_at,
      'name', coalesce(case when r.role = 'therapist' then t.display_name end, p.full_name, ''), 'phone', coalesce(p.phone, ''),
      'booking', case when b.id is null then null else jsonb_build_object('id', b.id, 'type_name', b.type_name, 'start_at', b.start_at, 'status', b.status, 'price', b.price,
        'customer', cp.full_name, 'customer_phone', coalesce(nullif(b.contact_phone, ''), cp.phone), 'therapist', bt.display_name, 'therapist_phone', tp.phone,
        'spa', s.name, 'spa_phone', s.phone) end)
      order by r.status, case when r.status = 'open' then r.id else -r.id end)
    from (select * from mb_reports where status = 'open' union all (select * from mb_reports where status = 'solved' order by id desc limit 50)) r
    left join mb_profiles p on p.id = r.reporter_id left join mb_therapists t on t.id = r.reporter_id
    left join mb_bookings b on b.id = r.booking_id left join mb_profiles cp on cp.id = b.customer_id
    left join mb_therapists bt on bt.id = b.therapist_id left join mb_profiles tp on tp.id = b.therapist_id left join mb_spas s on s.id = b.spa_id), '[]'::jsonb);
end $$;

-- 5. Admin: answer a report, and mark it solved when it is finished
create or replace function public.mb_admin_report_reply(p_id bigint, p_reply text, p_solved boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_admin(); r mb_reports; v_reply text := left(trim(coalesce(p_reply, '')), 1000);
begin
  select * into r from mb_reports where id = p_id for update;
  if not found then raise exception 'Report not found.'; end if;
  if r.status = 'solved' then raise exception 'This report is already solved.'; end if;
  if length(v_reply) < 3 then raise exception 'Please write an answer first.'; end if;
  update mb_reports set reply = v_reply, replied_at = now(), status = case when p_solved then 'solved' else 'open' end,
    done_at = case when p_solved then now() end, done_by = case when p_solved then v_uid end where id = r.id;
  if r.reporter_id is not null then
    perform mb_notify(r.reporter_id, case when p_solved then 'Your report is solved ✅' else 'Answer to your report 💬' end, v_reply,
      case when r.role = 'therapist' then 'therapist.html#bookings' else 'index.html#bookings' end);
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- 6. Who can call what
do $$ declare f text; begin
  foreach f in array array['mb_report_problem(text,text,bigint,text)','mb_my_reports(bigint)','mb_admin_reports()','mb_admin_report_reply(bigint,text,boolean)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon';
    execute 'grant execute on function public.' || f || ' to authenticated';
  end loop;
end $$;

-- Check (should show ok = 1)
select case when to_regclass('public.mb_reports') is not null
             and not has_table_privilege('authenticated', 'public.mb_reports', 'select')
             and has_function_privilege('authenticated', 'public.mb_report_problem(text,text,bigint,text)', 'execute')
             and not has_function_privilege('anon', 'public.mb_report_problem(text,text,bigint,text)', 'execute')
             and not has_function_privilege('anon', 'public.mb_admin_reports()', 'execute') then 1 else 0 end as ok;
