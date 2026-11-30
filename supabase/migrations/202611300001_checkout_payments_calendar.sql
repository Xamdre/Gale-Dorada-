-- Gale Dorada: base de checkout, trazabilidad de pagos y cola de Google Calendar.
-- Esta migración es aditiva: conserva los productos y pedidos existentes.
begin;

alter table public.orders
  add column if not exists customer_email text,
  add column if not exists delivery_department text,
  add column if not exists notes text not null default '',
  add column if not exists subtotal_cop bigint,
  add column if not exists shipping_cop bigint not null default 0,
  add column if not exists payment_provider text not null default 'wompi',
  add column if not exists payment_currency text not null default 'COP',
  add column if not exists payment_reference text,
  add column if not exists payment_transaction_id text,
  add column if not exists paid_at timestamptz,
  add column if not exists checkout_expires_at timestamptz,
  add column if not exists calendar_event_id text,
  add column if not exists calendar_sync_status text not null default 'not_ready',
  add column if not exists calendar_synced_at timestamptz,
  add column if not exists calendar_sync_error text;

-- Completa los pedidos creados con el esquema anterior.
update public.orders
set subtotal_cop = greatest(total_cop - shipping_cop, 0)
where subtotal_cop is null;

alter table public.orders
  alter column subtotal_cop set not null;

alter table public.order_items
  add column if not exists line_total_cop bigint;

update public.order_items
set line_total_cop = unit_price_cop::bigint * quantity::bigint
where line_total_cop is null;

alter table public.order_items
  alter column line_total_cop set not null;

create table if not exists public.payment_transactions (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  provider text not null default 'wompi',
  reference text not null,
  transaction_id text,
  amount_in_cents bigint not null check (amount_in_cents >= 0),
  currency text not null default 'COP' check (currency = 'COP'),
  status text not null default 'PENDING'
    check (status in ('PENDING','APPROVED','DECLINED','VOIDED','ERROR')),
  payment_method_type text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (provider, reference)
);

create unique index if not exists payment_transactions_provider_transaction_uidx
  on public.payment_transactions(provider, transaction_id)
  where transaction_id is not null;

create index if not exists payment_transactions_order_created_idx
  on public.payment_transactions(order_id, created_at desc);

create table if not exists public.payment_webhook_events (
  id uuid primary key default gen_random_uuid(),
  provider text not null default 'wompi',
  event_key text not null,
  event_type text not null,
  transaction_id text,
  order_id uuid references public.orders(id) on delete set null,
  payload_sha256 text not null,
  processing_status text not null default 'received'
    check (processing_status in ('received','processed','ignored','failed')),
  processing_error text,
  received_at timestamptz not null default now(),
  processed_at timestamptz,
  unique (provider, event_key)
);

create index if not exists payment_webhook_events_order_idx
  on public.payment_webhook_events(order_id, received_at desc);

create table if not exists public.calendar_sync_jobs (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null unique references public.orders(id) on delete cascade,
  provider text not null default 'google_calendar',
  event_id text not null unique,
  status text not null default 'pending'
    check (status in ('pending','processing','synced','failed')),
  attempt_count integer not null default 0 check (attempt_count >= 0),
  next_attempt_at timestamptz not null default now(),
  last_error text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint calendar_sync_event_id_format_ck
    check (event_id ~ '^[0-9a-v]{5,1024}$')
);

create index if not exists calendar_sync_jobs_pending_idx
  on public.calendar_sync_jobs(status, next_attempt_at);

-- Los intentos, webhooks y trabajos de sincronización son solo de servidor.
-- No se crean políticas para anon/authenticated; el service role del backend
-- opera estas tablas y nunca se expone al navegador.
alter table public.payment_transactions enable row level security;
alter table public.payment_webhook_events enable row level security;
alter table public.calendar_sync_jobs enable row level security;

create or replace function public.enqueue_calendar_sync_for_paid_order()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if new.payment_status = 'approved' then
      insert into public.calendar_sync_jobs (order_id, event_id)
      values (new.id, 'gd' || replace(new.id::text, '-', ''))
      on conflict (order_id) do nothing;

      update public.orders
      set calendar_sync_status = 'pending'
      where id = new.id;
    end if;
  elsif old.payment_status is distinct from new.payment_status
        and new.payment_status = 'approved' then
    insert into public.calendar_sync_jobs (order_id, event_id)
    values (new.id, 'gd' || replace(new.id::text, '-', ''))
    on conflict (order_id) do nothing;

    update public.orders
    set calendar_sync_status = 'pending'
    where id = new.id;
  end if;

  return new;
end;
$$;

drop trigger if exists orders_enqueue_calendar_after_payment on public.orders;
create trigger orders_enqueue_calendar_after_payment
after insert or update of payment_status on public.orders
for each row
execute function public.enqueue_calendar_sync_for_paid_order();

commit;
