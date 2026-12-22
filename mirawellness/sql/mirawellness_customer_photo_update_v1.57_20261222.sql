-- Mira Wellness v1.57: customers can add their own profile photo (shown in the top-right circle of the app).
-- Safe to run more than once. Changes nothing else: mb_me() is the same as v1.19 plus 'photo_url'.

-- 1. Where the photo is kept --------------------------------------------------------
alter table public.mb_profiles add column if not exists photo_url text not null default '';

-- 2. mb_me(): same as v1.19, now also returns photo_url ---------------------------------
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
      'photo_url', p.photo_url,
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

-- 3. Save (or remove, with '') my own photo. Only a photo in my own mb-photos folder. -----
create or replace function public.mb_save_my_photo(p_url text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile(); v_url text := trim(coalesce(p_url, ''));
begin
  if v_url <> '' and v_url !~ ('^https://[^/ ]+/storage/v1/object/public/mb-photos/' || v_uid || '/[A-Za-z0-9._-]+$') then
    raise exception 'Invalid photo.';
  end if;
  update mb_profiles set photo_url = v_url where id = v_uid;
  return mb_me();
end $$;
revoke all on function public.mb_save_my_photo(text) from public, anon;
grant execute on function public.mb_save_my_photo(text) to authenticated;

-- 4. Check -------------------------------------------------------------------------
select case when exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'mb_profiles' and column_name = 'photo_url')
             and to_regprocedure('public.mb_save_my_photo(text)') is not null
            then 1 else 0 end as ok;
