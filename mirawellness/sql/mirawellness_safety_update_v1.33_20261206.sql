-- Mira Wellness v1.33: therapist safety info (home address + emergency contact)
-- Only the therapist herself/himself and the admin can read it. Customers never see it.
-- Safe to run more than once. Ends with: ok = 1

alter table public.mb_therapists add column if not exists home_address       text not null default '';
alter table public.mb_therapists add column if not exists emergency_name     text not null default '';
alter table public.mb_therapists add column if not exists emergency_phone    text not null default '';
alter table public.mb_therapists add column if not exists emergency_relation text not null default '';

-- my own safety info
create or replace function public.mb_my_safety()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile();
begin
  return coalesce((select jsonb_build_object('home_address', t.home_address, 'emergency_name', t.emergency_name,
           'emergency_phone', t.emergency_phone, 'emergency_relation', t.emergency_relation,
           'complete', (length(trim(t.home_address)) >= 10 and length(trim(t.emergency_name)) >= 2
                        and length(regexp_replace(t.emergency_phone, '\D', '', 'g')) >= 10))
         from mb_therapists t where t.id = v_uid), '{}'::jsonb);
end $$;

create or replace function public.mb_save_my_safety(p_address text, p_name text, p_phone text, p_relation text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile();
begin
  if not exists (select 1 from mb_therapists where id = v_uid) then raise exception 'Please complete your therapist profile first.'; end if;
  if length(trim(coalesce(p_address,''))) < 10 then raise exception 'Please enter your full home address (house no., street, barangay, city).'; end if;
  if length(trim(coalesce(p_name,''))) < 2 then raise exception 'Please enter the name of your emergency contact person.'; end if;
  if length(regexp_replace(coalesce(p_phone,''), '\D', '', 'g')) < 10 then raise exception 'Please enter a valid mobile number for your emergency contact.'; end if;
  update mb_therapists set home_address = left(trim(p_address), 300), emergency_name = left(trim(p_name), 80),
         emergency_phone = left(trim(p_phone), 20), emergency_relation = left(trim(coalesce(p_relation,'')), 40), updated_at = now()
   where id = v_uid;
  return mb_my_safety();
end $$;

-- admin only: read one therapist's safety info
create or replace function public.mb_admin_therapist_safety(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return coalesce((select jsonb_build_object('home_address', t.home_address, 'emergency_name', t.emergency_name,
           'emergency_phone', t.emergency_phone, 'emergency_relation', t.emergency_relation)
         from mb_therapists t where t.id = p_id), '{}'::jsonb);
end $$;

revoke all on function public.mb_my_safety() from public, anon;
grant execute on function public.mb_my_safety() to authenticated;
revoke all on function public.mb_save_my_safety(text, text, text, text) from public, anon;
grant execute on function public.mb_save_my_safety(text, text, text, text) to authenticated;
revoke all on function public.mb_admin_therapist_safety(uuid) from public, anon;
grant execute on function public.mb_admin_therapist_safety(uuid) to authenticated;

-- Check (should show ok = 1)
select case when
    (select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'mb_therapists'
      and column_name in ('home_address','emergency_name','emergency_phone','emergency_relation')) = 4
    and exists (select 1 from pg_proc where proname = 'mb_save_my_safety')
    and exists (select 1 from pg_proc where proname = 'mb_admin_therapist_safety')
  then 1 else 0 end as ok;
