-- Mira Wellness v1.50: customers see NBI and NC II as a check or an x. A check shows only after admin confirmed the document.
-- Customers never receive the document itself. Safe to run more than once.

-- 1. Where the confirmation is kept. Already approved therapists with an NBI on file start with a check (approval required it until now).
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'mb_therapists' and column_name = 'nbi_ok') then
    alter table public.mb_therapists add column nbi_ok boolean not null default false;
    update public.mb_therapists set nbi_ok = true where status = 'approved' and nbi_doc_path <> '';
  end if;
end $$;
alter table public.mb_therapists add column if not exists ncii_ok boolean not null default false;

-- 2. A new document must be checked again
create or replace function public.mb_quals_reset()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.nbi_doc_path is distinct from old.nbi_doc_path then new.nbi_ok := false; end if;
  if new.cert_doc_path is distinct from old.cert_doc_path then new.ncii_ok := false; end if;
  return new;
end $$;
drop trigger if exists mb_quals_reset on public.mb_therapists;
create trigger mb_quals_reset before update on public.mb_therapists for each row execute function public.mb_quals_reset();

-- 3. For customers: only yes or no, only for approved therapists
create or replace function public.mb_quals(p_ids uuid[])
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_object_agg(id, jsonb_build_object('nbi', nbi_ok and nbi_doc_path <> '', 'ncii', ncii_ok and cert_doc_path <> '')), '{}')
  from mb_therapists where id = any(p_ids[1:200]) and status = 'approved';
$$;

-- 4. For admin: read all, and confirm or remove (p_path = the document admin was looking at)
create or replace function public.mb_admin_quals()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return (select coalesce(jsonb_object_agg(id, jsonb_build_object('nbi', nbi_ok, 'ncii', ncii_ok)), '{}') from mb_therapists);
end $$;

create or replace function public.mb_admin_set_qual(p_id uuid, p_key text, p_ok boolean, p_path text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_path text;
begin
  perform mb_require_admin();
  if p_key not in ('nbi','ncii') or p_ok is null then raise exception 'Unknown document.'; end if;
  select case p_key when 'nbi' then nbi_doc_path else cert_doc_path end into v_path from mb_therapists where id = p_id for update;
  if not found then raise exception 'Therapist not found.'; end if;
  if p_ok and v_path = '' then raise exception 'This document is not uploaded yet.'; end if;
  if p_ok and v_path is distinct from p_path then raise exception 'The therapist uploaded a new document. Please open the profile again and check it.'; end if;
  if p_key = 'nbi' then update mb_therapists set nbi_ok = p_ok where id = p_id;
  else update mb_therapists set ncii_ok = p_ok where id = p_id; end if;
  return jsonb_build_object('ok', true);
end $$;

-- 5. Who may call them
revoke all on function public.mb_quals_reset() from public, anon, authenticated;
revoke all on function public.mb_quals(uuid[]) from public;
grant execute on function public.mb_quals(uuid[]) to anon, authenticated;
revoke all on function public.mb_admin_quals() from public, anon;
grant execute on function public.mb_admin_quals() to authenticated;
revoke all on function public.mb_admin_set_qual(uuid, text, boolean, text) from public, anon;
grant execute on function public.mb_admin_set_qual(uuid, text, boolean, text) to authenticated;

-- Check (should show ok = 1)
select case when (select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'mb_therapists' and column_name in ('nbi_ok','ncii_ok')) = 2
             and jsonb_typeof(mb_quals('{}'::uuid[])) = 'object'
             and exists (select 1 from pg_trigger where tgname = 'mb_quals_reset')
             and pg_get_functiondef('public.mb_admin_set_therapist_status(uuid,text,text)'::regprocedure) not like '%NBI Clearance%' then 1 else 0 end as ok;
