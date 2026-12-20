-- Mira Wellness v1.49: NBI Clearance is optional. Admin can approve a therapist without it.
-- The valid ID, selfie with ID, signed Letter of Intent and Terms are still required. Safe to run more than once.

create or replace function public.mb_admin_set_therapist_status(p_id uuid, p_status text, p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare t mb_therapists; v_missing text[] := '{}';
begin
  perform mb_require_admin();
  if p_status not in ('pending','approved','suspended') then raise exception 'Unknown status.'; end if;
  select * into t from mb_therapists where id = p_id;
  if not found then raise exception 'Therapist not found.'; end if;
  if p_status = 'approved' then
    if t.id_doc_path = ''          then v_missing := v_missing || 'valid ID'::text; end if;
    if t.selfie_doc_path = ''      then v_missing := v_missing || 'selfie with ID'::text; end if;
    if t.loi_doc_path = ''         then v_missing := v_missing || 'signed Letter of Intent'::text; end if;
    if t.terms_accepted_at is null then v_missing := v_missing || 'Terms & Privacy acceptance'::text; end if;
    if array_length(v_missing, 1) > 0 then
      raise exception 'Cannot approve yet. Missing: %.', array_to_string(v_missing, ', ');
    end if;
  end if;
  update mb_therapists set status = p_status, admin_note = left(coalesce(p_note,''),300), updated_at = now() where id = p_id;
  perform mb_notify(p_id,
    case p_status when 'approved' then 'You are approved! 🎉' when 'suspended' then 'Account suspended' else 'Application update' end,
    case p_status when 'approved' then 'Customers can now find and book you. Make sure your services and schedule are set.'
                  else coalesce(nullif(p_note,''), 'Please check the app for details.') end,
    'therapist.html#home');
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.mb_admin_set_therapist_status(uuid, text, text) from public, anon;
grant execute on function public.mb_admin_set_therapist_status(uuid, text, text) to authenticated;

-- Check (should show ok = 1)
select case when d not like '%NBI Clearance%' and d like '%selfie with ID%' and d like '%mb_require_admin%' then 1 else 0 end as ok
from (select pg_get_functiondef('public.mb_admin_set_therapist_status(uuid,text,text)'::regprocedure) as d) x;
