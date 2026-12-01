-- La cassa usa RPC filtrate per i dati e ascolta solo la revisione della coda.
create table if not exists public.cashier_queue_signal (
  id boolean primary key default true check (id),
  revision bigint not null default 0
);
insert into public.cashier_queue_signal (id) values (true) on conflict (id) do nothing;
alter table public.cashier_queue_signal enable row level security;
revoke all on public.cashier_queue_signal from public, anon, authenticated;
grant select on public.cashier_queue_signal to authenticated;

drop policy if exists "Cassa legge la revisione della coda" on public.cashier_queue_signal;
create policy "Cassa legge la revisione della coda"
  on public.cashier_queue_signal for select to authenticated
  using (exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')));

create or replace function public.signal_cashier_queue_change()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if new.status <> 'in_attesa_pagamento' then return null; end if;
  elsif tg_op = 'DELETE' then
    if old.status <> 'in_attesa_pagamento' then return null; end if;
  elsif old.status is not distinct from new.status
    or (old.status <> 'in_attesa_pagamento' and new.status <> 'in_attesa_pagamento') then
    return null;
  end if;
  update public.cashier_queue_signal set revision = revision + 1 where id;
  return null;
end;
$$;
revoke execute on function public.signal_cashier_queue_change() from public, anon, authenticated;

drop trigger if exists signal_cashier_queue_change on public.orders;
create trigger signal_cashier_queue_change
  after insert or update of status or delete on public.orders
  for each row execute function public.signal_cashier_queue_change();

drop policy if exists "La cassa legge solo gli ordini da pagare" on public.orders;
do $$
begin
  if exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'orders') then
    alter publication supabase_realtime drop table public.orders;
  end if;
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'cashier_queue_signal') then
    alter publication supabase_realtime add table public.cashier_queue_signal;
  end if;
end;
$$;
