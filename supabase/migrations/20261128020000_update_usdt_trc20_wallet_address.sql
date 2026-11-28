begin;

-- Set the shared customer-facing USDT TRC20 deposit destination.
alter table public.settings
  add column if not exists payment_wallet_address text not null default 'TMo1sPsXgZ5NLaKawjGV4VqVghMzecSDZ9';

update public.settings
set payment_wallet_address = 'TMo1sPsXgZ5NLaKawjGV4VqVghMzecSDZ9',
    updated_at = now();

alter table public.topup_requests
  alter column wallet_address set default 'TMo1sPsXgZ5NLaKawjGV4VqVghMzecSDZ9';

commit;
