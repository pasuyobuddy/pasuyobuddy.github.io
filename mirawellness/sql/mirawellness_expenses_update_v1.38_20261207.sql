-- Mira Wellness 1.78: Expenses (for the financial statement in Admin > Money)
-- Safe to run more than once.
create table if not exists public.mb_expenses (
  id         bigserial primary key,
  day        date not null default (now() at time zone 'Asia/Manila')::date,
  category   text not null default 'Other',
  name       text not null default '',
  amount     numeric(12,2) not null check (amount > 0 and amount <= 10000000),
  note       text not null default '',
  created_by uuid,
  created_at timestamptz not null default now()
);
create index if not exists mb_expenses_day on public.mb_expenses (day);
alter table public.mb_expenses enable row level security;
revoke all on public.mb_expenses from anon, authenticated;
revoke all on sequence public.mb_expenses_id_seq from anon, authenticated;

create or replace function public.mb_admin_expenses(p_from date, p_to date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform mb_require_admin();
  return jsonb_build_object(
    'total', (select coalesce(sum(amount), 0) from mb_expenses where day between p_from and p_to),
    'by_cat', (select coalesce(jsonb_agg(jsonb_build_object('category', category, 'amount', s) order by s desc), '[]')
               from (select category, sum(amount) s from mb_expenses where day between p_from and p_to group by category) c),
    'rows', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'day', day, 'category', category, 'name', name, 'amount', amount, 'note', note) order by day desc, id desc), '[]')
             from (select * from mb_expenses where day between p_from and p_to order by day desc, id desc limit 300) x));
end $$;

create or replace function public.mb_admin_expense_save(p_id bigint, p_day date, p_category text, p_name text, p_amount numeric, p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  if p_amount is null or p_amount <= 0 then raise exception 'Please enter an amount.'; end if;
  if coalesce(trim(p_name), '') = '' then raise exception 'Please enter what it was for.'; end if;
  if p_id is null then
    insert into mb_expenses (day, category, name, amount, note, created_by)
    values (coalesce(p_day, (now() at time zone 'Asia/Manila')::date), coalesce(nullif(trim(p_category), ''), 'Other'), left(trim(p_name), 120), round(p_amount, 2), left(coalesce(p_note, ''), 300), auth.uid());
  else
    update mb_expenses set day = coalesce(p_day, day), category = coalesce(nullif(trim(p_category), ''), 'Other'), name = left(trim(p_name), 120),
           amount = round(p_amount, 2), note = left(coalesce(p_note, ''), 300) where id = p_id;
  end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.mb_admin_expense_delete(p_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform mb_require_admin();
  delete from mb_expenses where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.mb_admin_expenses(date, date) from public, anon;
grant execute on function public.mb_admin_expenses(date, date) to authenticated;
revoke all on function public.mb_admin_expense_save(bigint, date, text, text, numeric, text) from public, anon;
grant execute on function public.mb_admin_expense_save(bigint, date, text, text, numeric, text) to authenticated;
revoke all on function public.mb_admin_expense_delete(bigint) from public, anon;
grant execute on function public.mb_admin_expense_delete(bigint) to authenticated;
select 1 as ok;
