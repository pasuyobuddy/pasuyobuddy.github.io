-- Mira Wellness v1.51: no money is taken from a therapist's wallet for cancelling. Strikes, warnings and suspensions stay the same.
-- The customer's apology voucher stops too, because the therapist paid for it. Safe to run more than once.

create or replace function public.mb_cancel_penalty(b public.mb_bookings)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_h numeric := extract(epoch from (b.start_at - now())) / 3600; v_pts int;
begin
  if b.status not in ('confirmed','on_the_way') then return jsonb_build_object('points', 0, 'fee', 0, 'apology', 0, 'accepted', false); end if;
  v_pts := case when b.status = 'on_the_way' or v_h < 3 then 2 when v_h < 24 then 1 else 0 end;
  return jsonb_build_object('points', v_pts, 'fee', 0, 'apology', 0, 'accepted', true, 'hours', round(v_h, 1));
end $$;
revoke all on function public.mb_cancel_penalty(public.mb_bookings) from public, anon, authenticated;

-- Check (should show ok = 1)
select case when pg_get_functiondef('public.mb_cancel_penalty(public.mb_bookings)'::regprocedure) not like '%refund_fee_pct%' then 1 else 0 end as ok;
