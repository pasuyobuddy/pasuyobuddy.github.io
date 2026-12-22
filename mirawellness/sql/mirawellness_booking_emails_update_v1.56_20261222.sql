-- Mira Wellness v1.56: an email for every new booking, to the therapist (or spa), the customer and the admins.
-- The emails wait in mb_emails; the Edge Function "mb-email" sends them (Database Webhook on insert).
-- Needs v1.55. Safe to run more than once. Turn off with: update mb_settings set value = '0' where key = 'booking_emails';
set lock_timeout = '15s';

insert into public.mb_settings (key, value) values ('booking_emails', '1') on conflict (key) do nothing;

create table if not exists public.mb_emails (
  id         bigserial primary key,
  user_id    uuid references auth.users(id) on delete set null,
  to_email   text not null,
  kind       text not null check (kind in ('therapist_new','spa_new','customer_new','admin_new')),
  data       jsonb not null default '{}',
  status     text not null default 'queued' check (status in ('queued','sending','sent','failed','skipped')),
  tries      int not null default 0,
  error      text not null default '',
  created_at timestamptz not null default now(),
  sent_at    timestamptz
);
create index if not exists mb_emails_status on public.mb_emails (status, id);
create index if not exists mb_emails_user on public.mb_emails (user_id, created_at desc);
alter table public.mb_emails enable row level security;
revoke all on public.mb_emails from public, anon, authenticated;

-- the person's email (profile first, then login), or null
create or replace function public.mb_email_of(p_user uuid)
returns text language sql stable security definer set search_path = public as $$
  select e from (select lower(trim(coalesce(nullif(trim(p.email), ''), u.email, ''))) e
                 from auth.users u left join mb_profiles p on p.id = u.id where u.id = p_user) x
  where e ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$';
$$;

-- put one email in the queue. Never stops a booking: any problem is ignored.
create or replace function public.mb_queue_email(p_user uuid, p_kind text, p_data jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare v_to text;
begin
  if coalesce((select value from mb_settings where key = 'booking_emails'), '1') <> '1' then return; end if;
  v_to := mb_email_of(p_user);
  if v_to is null then return; end if;
  -- no more than 20 emails a day to one person
  if (select count(*) from mb_emails where user_id = p_user and created_at > now() - interval '1 day') >= 20 then return; end if;
  insert into mb_emails (user_id, to_email, kind, data) values (p_user, v_to, p_kind, coalesce(p_data, '{}'));
exception when others then
  raise warning 'mb_queue_email: %', sqlerrm;
end $$;

-- therapists and spas: the same moment the app tells them about a new booking
create or replace function public.mb_notifications_email()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.title in ('New booking request', '🔔 Open booking near you', '🔔 New booking request') then
    perform mb_queue_email(new.user_id, case when new.link like 'spa.html%' then 'spa_new' else 'therapist_new' end,
      jsonb_build_object('title', new.title, 'body', new.body, 'link', new.link));
  end if;
  return null;
end $$;
drop trigger if exists mb_notifications_email on public.mb_notifications;
create trigger mb_notifications_email after insert on public.mb_notifications for each row execute function public.mb_notifications_email();

-- customer and admins: a new request (any nearby therapist, or a spa)
create or replace function public.mb_requests_email()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_who text; v_name text; v jsonb;
begin
  if new.from_booking is not null then return null; end if;   -- sent again after a "not accepted": the customer already had an email
  v_who := case when new.spa_id is null then '' else coalesce((select name from mb_spas where id = new.spa_id), 'the spa') end;
  select full_name into v_name from mb_profiles where id = new.customer_id;
  v := jsonb_build_object('ref', 'R' || new.id, 'type', new.type_name, 'duration', new.duration_min, 'when', mb_when(new.start_at), 'area', new.area,
    'spa', v_who, 'customer', coalesce(nullif(v_name, ''), 'A customer'), 'minutes', mb_setting_int('open_request_min', 30));
  perform mb_queue_email(new.customer_id, 'customer_new', v);
  perform mb_queue_email(a.user_id, 'admin_new', v) from mb_admins a;
  return null;
end $$;
drop trigger if exists mb_requests_email on public.mb_requests;
create trigger mb_requests_email after insert on public.mb_requests for each row execute function public.mb_requests_email();

-- customer and admins: a booking with one chosen therapist (not one made from a request, that one had its email)
create or replace function public.mb_bookings_email()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_name text; v jsonb;
begin
  if new.status <> 'pending' or coalesce(current_setting('mb.taking', true), '') = '1' then return null; end if;
  select full_name into v_name from mb_profiles where id = new.customer_id;
  v := jsonb_build_object('ref', '#' || new.id, 'type', new.type_name, 'duration', new.duration_min, 'when', mb_when(new.start_at), 'area', new.area,
    'therapist', coalesce((select display_name from mb_therapists where id = new.therapist_id), 'your therapist'),
    'customer', coalesce(nullif(v_name, ''), 'A customer'), 'price', new.price, 'minutes', mb_setting_int('accept_min', 15));
  perform mb_queue_email(new.customer_id, 'customer_new', v);
  perform mb_queue_email(a.user_id, 'admin_new', v) from mb_admins a;
  return null;
end $$;
drop trigger if exists mb_bookings_email on public.mb_bookings;
create trigger mb_bookings_email after insert on public.mb_bookings for each row execute function public.mb_bookings_email();

do $$ declare f text; begin
  foreach f in array array['mb_email_of(uuid)','mb_queue_email(uuid,text,jsonb)','mb_notifications_email()','mb_requests_email()','mb_bookings_email()'] loop
    execute 'revoke all on function public.' || f || ' from public, anon, authenticated';
  end loop;
end $$;

-- Check (should show ok = 1)
select case when to_regclass('public.mb_emails') is not null
             and not has_table_privilege('authenticated', 'public.mb_emails', 'select')
             and not has_function_privilege('authenticated', 'public.mb_queue_email(uuid,text,jsonb)', 'execute')
             and (select count(*) from pg_trigger where tgname in ('mb_notifications_email','mb_requests_email','mb_bookings_email')) = 3
             and exists (select 1 from mb_settings where key = 'booking_emails') then 1 else 0 end as ok;
