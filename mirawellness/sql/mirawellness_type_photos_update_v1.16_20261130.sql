-- =====================================================================
-- Mira Wellness - massage type photos update v1.16 (2026-11-30)
--
-- What it does:
--   * Admin can upload a photo for each massage type (Admin > Settings >
--     Massage types). The app shows it on the home photo, the service
--     cards and the booking page. No photo = the app's default photo.
--
-- How to run:
--   Supabase > SQL Editor > New query > paste ALL of this > Run.
--   Run it AFTER the earlier updates. Safe to run again. Ends with ok = 1.
-- =====================================================================

set lock_timeout = '15s';

alter table public.mb_massage_types add column if not exists image_url text not null default '';

-- public list of massage types (+ photo)
create or replace function public.mb_massage_types()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'description', description, 'image_url', image_url) order by sort, name), '[]')
  from mb_massage_types where active;
$$;

-- admin settings (+ type photo)
create or replace function public.mb_admin_settings()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return jsonb_build_object(
    'settings', (select coalesce(jsonb_object_agg(key, value), '{}') from mb_settings),
    'types', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'description', description, 'active', active,
                'sort', sort, 'image_url', image_url) order by sort, name), '[]') from mb_massage_types));
end $$;

-- admin sets or removes a type photo (only photos uploaded to our own public photo storage)
create or replace function public.mb_admin_set_type_image(p_id int, p_url text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  if not exists (select 1 from mb_massage_types where id = p_id) then raise exception 'Massage type not found.'; end if;
  if coalesce(p_url, '') <> '' and p_url !~ '^https?://[^/]+/storage/v1/object/public/mb-photos/[^ ]+$' then
    raise exception 'Please upload the photo from this page.';
  end if;
  update mb_massage_types set image_url = coalesce(p_url, '') where id = p_id;
  return mb_admin_settings();
end $$;

revoke all on function public.mb_admin_set_type_image(int, text) from public, anon;
grant execute on function public.mb_admin_set_type_image(int, text) to authenticated;
grant execute on function public.mb_massage_types() to anon, authenticated;

select case when
    exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'mb_massage_types' and column_name = 'image_url')
    and exists (select 1 from pg_proc where proname = 'mb_admin_set_type_image')
  then 1 else 0 end as ok;
