-- =====================================================================
-- Mira Wellness - the customer's GCash deposit covers the commission v1.32 (2026-12-05)
-- For a CASH booking the customer pays a GCash deposit (for example PHP 200) after the therapist accepts.
-- Mira Wellness already holds that money, so it pays our commission:
--   * deposit >= commission: the therapist needs NO wallet balance to accept.
--   * deposit < commission: she only needs the difference in her wallet (no PHP 200 minimum).
--   * no deposit (online payments off): the old rule stays (minimum balance + commission).
-- GCash bookings never needed a wallet balance. How to run: Supabase > SQL Editor > New query > paste ALL > Run. ok = 1.
-- =====================================================================

-- commission still owed from the wallet after the deposit (can be negative = the rest is the therapist's)
create or replace function public.mb_booking_net_commission(b public.mb_bookings)
returns numeric language sql immutable as $$
  select case when b.payment_method = 'cash'
              then b.commission - case when b.deposit_amount > 0 and (b.paid_at is not null or b.status in ('pending','awaiting_payment')) then b.deposit_amount else 0 end
              else 0 end;
$$;

create or replace function public.mb_bookings_wallet_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare s jsonb; v_net numeric; v_need numeric; v_min numeric := mb_setting_int('wallet_min_balance', 0);
begin
  if new.status = 'confirmed' and old.status = 'pending' and new.payment_method = 'cash' then
    v_net := greatest(0, new.commission - greatest(0, coalesce(new.deposit_amount, 0)));
    v_need := case when coalesce(new.deposit_amount, 0) > 0 then v_net else greatest(v_min, v_net) end;
    if v_need > 0 then
      s := mb_wallet_state(new.therapist_id, new.id);
      if (s->>'available')::numeric < v_need then
        raise exception 'Please top up your wallet first. You need ₱% available to accept this cash booking (you have ₱%). Go to Earnings → Top up.',
          to_char(v_need, 'FM999,999'), to_char(greatest(0, (s->>'available')::numeric), 'FM999,999');
      end if;
    end if;
  end if;
  return new;
end $$;

select case when pg_get_functiondef('public.mb_bookings_wallet_check()'::regprocedure) like '%deposit_amount%' then 1 else 0 end as ok;
