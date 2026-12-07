-- Mira Wellness 1.74: which days can be booked (grey out dead days on the date strip)
-- Safe to run more than once.
create or replace function public.mb_day_status(p_therapist uuid, p_duration int, p_area text default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  v_today date := (now() at time zone 'Asia/Manila')::date;
  v_days  int  := mb_setting_int('booking_days', 14);
  v_from  timestamptz := mb_th_free_from(p_therapist);
  d date; st text; out jsonb := '[]'::jsonb;
begin
  for i in 0..v_days loop
    d := v_today + i;
    if exists (select 1 from mb_blocked_dates where therapist_id = p_therapist and day = d) then st := 'off';
    elsif not exists (select 1 from mb_availability where therapist_id = p_therapist and weekday = extract(dow from d)::int) then st := 'off';
    elsif v_from >= ((d + 1) at time zone 'Asia/Manila') then st := 'away';
    elsif jsonb_array_length(mb_get_slots(p_therapist, d, p_duration, p_area)) = 0 then st := 'full';
    else st := 'ok'; end if;
    out := out || jsonb_build_array(jsonb_build_object('d', d, 's', st));
  end loop;
  return out;
end $$;
grant execute on function public.mb_day_status(uuid, int, text) to anon, authenticated;
select 1 as ok;
