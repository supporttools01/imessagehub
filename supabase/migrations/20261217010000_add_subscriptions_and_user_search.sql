-- iMessage Hub subscriptions: 49 USDT / 30 days.
-- Run this migration in Supabase SQL Editor before deploying the UI.

create table if not exists public.subscription_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  user_email text not null,
  amount numeric(10,2) not null default 49.00 check (amount = 49.00),
  duration_days integer not null default 30 check (duration_days = 30),
  network text not null default 'TRC20' check (network = 'TRC20'),
  wallet_address text not null,
  tx_hash text not null,
  status text not null default 'pending'
    check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now(),
  reviewed_at timestamptz,
  reviewed_by uuid references auth.users(id) on delete set null,
  rejection_reason text
);

create unique index if not exists subscription_requests_tx_hash_uidx
  on public.subscription_requests (lower(network), lower(btrim(tx_hash)));

create index if not exists subscription_requests_user_created_idx
  on public.subscription_requests (user_id, created_at desc);

create table if not exists public.user_subscriptions (
  user_id uuid primary key references auth.users(id) on delete cascade,
  starts_at timestamptz not null,
  expires_at timestamptz not null,
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id) on delete set null,
  last_request_id uuid references public.subscription_requests(id) on delete set null
);

alter table public.subscription_requests enable row level security;
alter table public.user_subscriptions enable row level security;
revoke all on public.subscription_requests from anon, authenticated;
revoke all on public.user_subscriptions from anon, authenticated;

drop policy if exists "subscription requests own read" on public.subscription_requests;
create policy "subscription requests own read"
on public.subscription_requests for select to authenticated
using (user_id = (select auth.uid()) or public.is_admin());

create policy "subscription own read"
on public.user_subscriptions for select to authenticated
using (user_id = (select auth.uid()) or public.is_admin());

create or replace function public.submit_subscription_request(p_tx_hash text, p_wallet_address text)
returns uuid
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_user_id uuid := auth.uid();
  v_email text := auth.jwt()->>'email';
  v_request_id uuid;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;
  if not exists (select 1 from public.profiles where id = v_user_id and status = 'active') then
    raise exception 'This account is blocked';
  end if;
  if nullif(btrim(p_tx_hash), '') is null then raise exception 'Transaction hash is required'; end if;
  if p_wallet_address is distinct from (select payment_wallet_address from public.settings order by updated_at desc nulls last limit 1) then
    raise exception 'Payment wallet address mismatch';
  end if;
  if exists (
    select 1 from public.subscription_requests
    where user_id = v_user_id and status = 'pending'
  ) then raise exception 'You already have a pending subscription request'; end if;

  insert into public.subscription_requests
    (user_id, user_email, amount, duration_days, network, wallet_address, tx_hash)
  values
    (v_user_id, coalesce(v_email,''), 49, 30, 'TRC20', p_wallet_address, btrim(p_tx_hash))
  returning id into v_request_id;
  return v_request_id;
end;
$$;

create or replace function public.get_my_subscription()
returns table (starts_at timestamptz, expires_at timestamptz, remaining_days integer, is_active boolean, pending_request boolean)
language sql
security definer
set search_path = public, auth, pg_temp
as $$
  select
    s.starts_at,
    s.expires_at,
    greatest(0, ceil(extract(epoch from (s.expires_at - now())) / 86400.0)::integer),
    coalesce(s.expires_at > now(), false),
    exists (
      select 1 from public.subscription_requests r
      where r.user_id = auth.uid() and r.status = 'pending'
    )
  from (select auth.uid() as user_id) u
  left join public.user_subscriptions s on s.user_id = u.user_id;
$$;

create or replace function public.admin_subscription_requests()
returns table (
  id uuid, user_id uuid, user_email text, amount numeric, duration_days integer,
  network text, wallet_address text, tx_hash text, status text, created_at timestamptz,
  current_expires_at timestamptz, remaining_days integer
)
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
begin
  if not public.is_admin() then raise exception 'Not authorized'; end if;
  return query
  select r.id, r.user_id, r.user_email, r.amount, r.duration_days,
    r.network, r.wallet_address, r.tx_hash, r.status, r.created_at,
    s.expires_at,
    coalesce(greatest(0, ceil(extract(epoch from (s.expires_at - now())) / 86400.0)::integer), 0)
  from public.subscription_requests r
  left join public.user_subscriptions s on s.user_id = r.user_id
  order by (r.status = 'pending') desc, r.created_at desc;
end;
$$;

create or replace function public.admin_review_subscription(p_request_id uuid, p_approve boolean, p_rejection_reason text default null)
returns timestamptz
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_request public.subscription_requests%rowtype;
  v_now timestamptz := now();
  v_start timestamptz;
  v_expiry timestamptz;
begin
  if not public.is_admin() then raise exception 'Not authorized'; end if;
  select * into v_request from public.subscription_requests where id = p_request_id for update;
  if not found then raise exception 'Subscription request not found'; end if;
  if v_request.status <> 'pending' then raise exception 'Request has already been reviewed'; end if;

  if not p_approve then
    update public.subscription_requests
      set status = 'rejected', reviewed_at = v_now, reviewed_by = auth.uid(),
          rejection_reason = nullif(btrim(p_rejection_reason), '')
      where id = p_request_id;
    return null;
  end if;

  select case when expires_at > v_now then expires_at else v_now end
    into v_start from public.user_subscriptions where user_id = v_request.user_id for update;
  v_start := coalesce(v_start, v_now);
  v_expiry := v_start + make_interval(days => v_request.duration_days);

  insert into public.user_subscriptions
    (user_id, starts_at, expires_at, updated_at, updated_by, last_request_id)
  values (v_request.user_id, v_start, v_expiry, v_now, auth.uid(), v_request.id)
  on conflict (user_id) do update
    set starts_at = excluded.starts_at, expires_at = excluded.expires_at,
        updated_at = excluded.updated_at, updated_by = excluded.updated_by,
        last_request_id = excluded.last_request_id;

  update public.subscription_requests
    set status = 'approved', reviewed_at = v_now, reviewed_by = auth.uid()
    where id = p_request_id;

  return v_expiry;
end;
$$;

-- Search by full user UUID or exact/partial email from the private auth schema.
create or replace function public.admin_find_user(p_query text)
returns table (
  user_id uuid, email text, full_name text, role text, status text,
  wallet_balance numeric, approved_topups numeric, pending_topups numeric,
  campaign_count bigint, total_campaign_spend numeric, latest_source_file text,
  last_activity timestamptz, subscription_expires_at timestamptz,
  subscription_remaining_days integer, subscription_active boolean
)
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare v_query text := lower(btrim(coalesce(p_query,'')));
begin
  if not public.is_admin() then raise exception 'Not authorized'; end if;
  if length(v_query) < 3 then raise exception 'Enter at least 3 characters to search'; end if;
  return query
  select p.id, coalesce(au.email,p.email,''), p.full_name, p.role, p.status,
    coalesce(w.balance,0),
    coalesce(t.approved,0),
    coalesce(t.pending,0),
    coalesce(c.campaign_count,0),
    coalesce(c.total_spend,0),
    c.latest_source_file,
    greatest(p.created_at, coalesce(c.last_activity,p.created_at)),
    s.expires_at,
    coalesce(greatest(0,ceil(extract(epoch from (s.expires_at-now()))/86400.0)::integer),0),
    coalesce(s.expires_at > now(),false)
  from public.profiles p
  left join auth.users au on au.id = p.id
  left join public.wallets w on w.user_id = p.id
  left join lateral (
    select sum(case when status = 'paid' then amount else 0 end) as approved,
           sum(case when status = 'pending' then amount else 0 end) as pending
    from public.topup_requests where user_id = p.id
  ) t on true
  left join lateral (
    select count(*) as campaign_count, sum(total_cost) as total_spend,
           max(updated_at) as last_activity, (array_agg(name order by updated_at desc))[1] as latest_source_file
    from public.campaigns where user_id = p.id
  ) c on true
  left join public.user_subscriptions s on s.user_id = p.id
  where p.role not in ('admin','owner')
    and (
      p.id::text = v_query
      or lower(coalesce(au.email,p.email,'')) like '%' || v_query || '%'
      or lower(coalesce(p.full_name,'')) like '%' || v_query || '%'
    )
  order by p.created_at desc
  limit 30;
end;
$$;

revoke execute on function public.submit_subscription_request(text,text) from public, anon;
grant execute on function public.submit_subscription_request(text,text) to authenticated;
revoke execute on function public.get_my_subscription() from public, anon;
grant execute on function public.get_my_subscription() to authenticated;
revoke execute on function public.admin_subscription_requests() from public, anon;
grant execute on function public.admin_subscription_requests() to authenticated;
revoke execute on function public.admin_review_subscription(uuid,boolean,text) from public, anon;
grant execute on function public.admin_review_subscription(uuid,boolean,text) to authenticated;
revoke execute on function public.admin_find_user(text) from public, anon;
grant execute on function public.admin_find_user(text) to authenticated;
