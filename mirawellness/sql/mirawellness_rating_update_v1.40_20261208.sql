-- Mira Wellness 1.81: show your rating on the booking card + reminder after 2 days if not rated
-- Safe to run more than once.
alter table public.mb_bookings add column if not exists rate_reminded boolean not null default false;

-- the customer's own ratings for a list of bookings
create or replace function public.mb_my_review_stars(p_ids bigint[])
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := mb_require_login();
begin
  return coalesce((select jsonb_agg(jsonb_build_object('id', r.booking_id, 'stars', r.stars, 'comment', r.comment))
                   from mb_reviews r where r.customer_id = v_uid and r.booking_id = any(coalesce(p_ids, '{}'::bigint[]))), '[]'::jsonb);
end $$;
revoke all on function public.mb_my_review_stars(bigint[]) from public, anon;
grant execute on function public.mb_my_review_stars(bigint[]) to authenticated;

-- 2 days after the massage: one reminder to rate (they can still rate later)
create or replace function public.mb_rate_reminders()
returns int language plpgsql security definer set search_path = public as $$
declare b record; n int := 0;
begin
  for b in select * from mb_bookings x
           where x.status = 'completed' and x.rate_reminded = false
             and x.end_at < now() - interval '2 days' and x.end_at > now() - interval '14 days'
             and not exists (select 1 from mb_reviews r where r.booking_id = x.id)
           for update skip locked loop
    update mb_bookings set rate_reminded = true where id = b.id;
    perform mb_notify(b.customer_id, 'How was your massage? ⭐', 'Please rate your ' || b.type_name || ' on ' || mb_when(b.start_at) || '. It takes 5 seconds and helps your therapist.', 'index.html#bookings');
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function public.mb_rate_reminders() from public, anon, authenticated;

do $$ begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'mb_ratereminder';
  perform cron.schedule('mb_ratereminder', '17 * * * *', 'select public.mb_rate_reminders()');
exception when others then
  raise notice 'pg_cron not available (%). Rating reminders will not be sent.', sqlerrm;
end $$;

select case when exists (select 1 from pg_proc where proname = 'mb_my_review_stars')
             and exists (select 1 from pg_proc where proname = 'mb_rate_reminders')
             and exists (select 1 from information_schema.columns where table_name = 'mb_bookings' and column_name = 'rate_reminded')
  then 1 else 0 end as ok;
