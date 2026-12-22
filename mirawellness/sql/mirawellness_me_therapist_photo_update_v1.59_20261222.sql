-- Mira Wellness v1.59: if my account is also a therapist and I uploaded no customer photo,
-- the customer app shows my therapist photo (top right and Profile).
-- Safe to run more than once. Only changes one line of mb_me().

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
      'photo_url', coalesce(nullif(p.photo_url, ''), (select nullif(t.photo_url, '') from mb_therapists t where t.id = p.id), ''),   -- own customer photo, else my therapist photo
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
revoke all on function public.mb_me() from public, anon;
grant execute on function public.mb_me() to authenticated;

-- Check (should show ok = 1)
select case when pg_get_functiondef('public.mb_me()'::regprocedure) like '%mb_therapists t where t.id = p.id%' then 1 else 0 end as ok;
