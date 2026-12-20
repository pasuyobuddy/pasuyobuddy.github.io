-- Mira Wellness v1.48: open requests show the therapist the customer's name, address and the full payment breakdown before accepting.
-- The customer's phone number stays hidden until a therapist accepts. Safe to run more than once.

create or replace function public.mb_open_requests()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_require_therapist(); v_pct int := mb_setting_int('commission_pct', 20);
        v_online boolean := coalesce((select value from mb_settings where key = 'online_payments'), '') in ('test','live');
begin
  -- the same sums as a real booking: price - discount + time charge, commission on the list price (Mira's part of a discount comes out of it)
  return (select coalesce(jsonb_agg(mb_req_json(r) || jsonb_build_object(
             'customer_name', (select full_name from mb_profiles where id = r.customer_id), 'address', r.address, 'notes', left(r.notes, 140),
             'list_price', c.list, 'discount', c.disc, 'discount_label', c.label, 'time_surcharge', c.sur, 'time_surcharge_label', c.sur_label,
             'price', t.total, 'commission', c.comm, 'earning', t.total - c.comm,
             'deposit_amount', case when r.payment_method = 'cash' and v_online then least(t.total, greatest(0, mb_setting_int('deposit_amount', 0))) else 0 end
           ) order by r.start_at), '[]')
          from mb_requests r
          join lateral (select mb_req_service(r, v_uid) as sid) q on q.sid is not null
          join lateral (select mb_price_calc(r.customer_id, q.sid, r.code, null) as p, mb_surcharge_calc(r.start_at) as s) x on true
          join lateral (select (x.p->>'list_price')::numeric as list, (x.p->>'discount')::numeric as disc, x.p->>'label' as label,
                               (x.s->>'amount')::numeric as sur, x.s->>'label' as sur_label,
                               round((x.p->>'list_price')::numeric * v_pct / 100.0) - (x.p->>'discount_mira')::numeric as comm) c on true
          join lateral (select c.list - c.disc + c.sur as total) t on true
          where r.status = 'open' and r.expires_at > now());
end $$;

revoke all on function public.mb_open_requests() from public, anon;
grant execute on function public.mb_open_requests() to authenticated;

-- Check (should show ok = 1)
select case when pg_get_functiondef('public.mb_open_requests()'::regprocedure) like '%customer_name%' then 1 else 0 end as ok;
