-- Mira Wellness v1.34: the customer can mark the massage as done, and stuck "In progress" bookings finish by themselves
-- Safe to run more than once. Ends with: ok = 1

-- 1. Customer taps "Massage done"
create or replace function public.mb_customer_complete(p_booking bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := mb_ensure_profile(); b mb_bookings;
begin
  select * into b from mb_bookings where id = p_booking and customer_id = v_uid for update;
  if not found then raise exception 'Booking not found.'; end if;
  if b.status = 'completed' then return jsonb_build_object('ok', true, 'status', 'completed'); end if;
  if not (b.status = 'in_progress' or (b.status in ('confirmed','on_the_way') and b.end_at < now())) then
    raise exception 'You can mark the massage as done after it has started.';
  end if;
  update mb_bookings set status = 'completed', updated_at = now(),
         payment_status = case when payment_method = 'cash' then 'paid' else payment_status end
   where id = b.id;
  perform mb_notify(b.therapist_id, 'Massage completed ✅', 'The customer confirmed the ' || b.type_name || ' on ' || mb_when(b.start_at) || ' is done.', 'therapist.html#bookings');
  return jsonb_build_object('ok', true, 'status', 'completed');
end $$;

-- 2. Safety net: a massage that was started but nobody finished is completed 6 hours after it should have ended
create or replace function public.mb_auto_complete()
returns int language plpgsql security definer set search_path = public as $$
declare b record; n int := 0;
begin
  for b in select * from mb_bookings where status = 'in_progress' and end_at < now() - interval '6 hours' for update skip locked loop
    update mb_bookings set status = 'completed', updated_at = now(),
           payment_status = case when payment_method = 'cash' then 'paid' else payment_status end
     where id = b.id;
    perform mb_notify(b.customer_id, 'Massage completed', 'Your ' || b.type_name || ' on ' || mb_when(b.start_at) || ' was completed. Tap to rate your therapist.', 'index.html#bookings');
    perform mb_notify(b.therapist_id, 'Massage completed automatically', 'The ' || b.type_name || ' on ' || mb_when(b.start_at) || ' was not marked as done, so we completed it. Please tap Complete next time.', 'therapist.html#bookings');
    n := n + 1;
  end loop;
  return n;
end $$;

revoke all on function public.mb_customer_complete(bigint) from public, anon;
grant execute on function public.mb_customer_complete(bigint) to authenticated;
revoke all on function public.mb_auto_complete() from public, anon, authenticated;

-- 3. Run the safety net every 10 minutes
do $$ begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'mb_autocomplete';
  perform cron.schedule('mb_autocomplete', '*/10 * * * *', 'select public.mb_auto_complete()');
exception when others then
  raise notice 'pg_cron not available (%). Bookings will not auto-complete.', sqlerrm;
end $$;

-- Check (should show ok = 1)
select case when exists (select 1 from pg_proc where proname = 'mb_customer_complete')
             and exists (select 1 from pg_proc where proname = 'mb_auto_complete') then 1 else 0 end as ok;
