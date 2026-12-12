-- Mira Wellness v1.42: choose the notification sounds in Admin → Settings → Notification sounds
-- Safe to run more than once. Ends with ok = 1.
--   mb_sound_prefs()        : anyone (the app and website read it) -> which sound each type plays + a version number
--   mb_admin_save_sounds()  : admin only; saves the three choices and raises the version when something changed
-- Sound ids: jingle, message, general (Soft bell), voice, bowl, chimes, harp, marimba, piano.
-- Version starts at 2 (the old sounds.json file is version 1), so phones always take the admin's choice.

insert into mb_settings (key, value) values
  ('sound_booking', 'jingle'), ('sound_message', 'message'), ('sound_general', 'general'), ('sound_version', '2')
on conflict (key) do nothing;

create or replace function public.mb_sound_ids() returns text[]
language sql immutable as $$ select array['jingle','message','general','voice','bowl','chimes','harp','marimba','piano'] $$;

create or replace function public.mb_sound_prefs()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'version', coalesce(nullif((select value from mb_settings where key = 'sound_version'), '')::int, 2),
    'booking', case when (select value from mb_settings where key = 'sound_booking') = any (mb_sound_ids()) then (select value from mb_settings where key = 'sound_booking') else 'jingle' end,
    'message', case when (select value from mb_settings where key = 'sound_message') = any (mb_sound_ids()) then (select value from mb_settings where key = 'sound_message') else 'message' end,
    'general', case when (select value from mb_settings where key = 'sound_general') = any (mb_sound_ids()) then (select value from mb_settings where key = 'sound_general') else 'general' end);
$$;

create or replace function public.mb_admin_save_sounds(p_booking text, p_message text, p_general text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare old jsonb; v int;
begin
  perform mb_require_admin();
  if p_booking is null or p_message is null or p_general is null
     or not (p_booking = any (mb_sound_ids())) or not (p_message = any (mb_sound_ids())) or not (p_general = any (mb_sound_ids())) then
    raise exception 'Please choose a sound from the list.';
  end if;
  old := mb_sound_prefs();
  v := (old->>'version')::int;
  if old->>'booking' is distinct from p_booking or old->>'message' is distinct from p_message or old->>'general' is distinct from p_general then
    v := v + 1;
  end if;
  insert into mb_settings (key, value) values ('sound_booking', p_booking), ('sound_message', p_message), ('sound_general', p_general), ('sound_version', v::text)
  on conflict (key) do update set value = excluded.value;
  return mb_sound_prefs();
end $$;

revoke all on function public.mb_sound_prefs() from public;
grant execute on function public.mb_sound_prefs() to anon, authenticated;
revoke all on function public.mb_admin_save_sounds(text, text, text) from public, anon;
grant execute on function public.mb_admin_save_sounds(text, text, text) to authenticated;

select 1 as ok where exists (select 1 from pg_proc where proname = 'mb_admin_save_sounds')
  and (mb_sound_prefs()->>'version')::int >= 2;
