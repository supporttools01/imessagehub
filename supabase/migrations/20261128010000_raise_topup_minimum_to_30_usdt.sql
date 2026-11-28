begin;

alter table public.settings
  drop constraint if exists settings_minimum_topup_amount_check;
alter table public.settings
  add constraint settings_minimum_topup_amount_check
  check (minimum_topup_amount >= 30);

update public.settings
set minimum_topup_amount = 30,
    updated_at = now();

drop policy if exists "topups own pending insert" on public.topup_requests;
create policy "topups own pending insert"
on public.topup_requests
for insert
to authenticated
with check (
  (select auth.uid()) = user_id
  and status = 'pending'
  and approved_at is null
  and approved_by is null
  and amount >= 30
  and network = 'TRC20'
  and nullif(btrim(tx_hash), '') is not null
  and user_email = (select auth.jwt()->>'email')
);

commit;
