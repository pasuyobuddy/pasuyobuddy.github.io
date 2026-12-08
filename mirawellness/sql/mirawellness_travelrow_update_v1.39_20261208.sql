-- Mira Wellness 1.80: the price summary always says what happened with the travel fee
-- (adds travel_on and travel_has_base to the quote). Safe to run more than once.
create or replace function public.mb_quote_v3(p_service bigint, p_code text default '', p_addons bigint[] default null, p_lat numeric default null, p_lng numeric default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare r jsonb; tc jsonb;
begin
  r := mb_quote_v2(p_service, p_code, p_addons);
  if r is null then return null; end if;
  tc := mb_travel_calc(p_service, p_lat, p_lng);
  return r || jsonb_build_object('price', (r->>'price')::numeric + coalesce((tc->>'fee')::numeric, 0),
      'travel_fee', coalesce((tc->>'fee')::numeric, 0), 'travel_km', coalesce((tc->>'km')::numeric, 0),
      'travel_too_far', coalesce((tc->>'too_far')::boolean, false), 'travel_needs_gps', coalesce((tc->>'needs_gps')::boolean, false),
      'travel_on', coalesce((tc->>'on')::boolean, true), 'travel_has_base', coalesce((tc->>'has_base')::boolean, true));
end $$;
revoke all on function public.mb_quote_v3(bigint, text, bigint[], numeric, numeric) from public;
grant execute on function public.mb_quote_v3(bigint, text, bigint[], numeric, numeric) to anon, authenticated;
select case when pg_get_functiondef('public.mb_quote_v3(bigint,text,bigint[],numeric,numeric)'::regprocedure) like '%travel_has_base%' then 1 else 0 end as ok;
