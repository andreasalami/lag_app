-- LAG — schema Supabase definitivo e aggiornabile
-- Può essere eseguito su un DB nuovo o su quello esistente.
-- Non elimina utenti, credenziali o dati applicativi.
-- Esecuzione: Supabase > Database > SQL Editor > New query > copia-incolla > Run
--
-- Stato finale, non storia: ogni funzione compare UNA volta sola, nella sua
-- versione viva, e l'intero file è una singola transazione (o passa tutto, o
-- non cambia niente). La storia sta in supabase/migrations/.
-- `scripts/security/verify-schema-matches-migrations.mjs` fallisce la CI se
-- questo file e la catena di migration smettono di descrivere lo stesso
-- database, o se una funzione torna a essere definita due volte.

begin;

create extension if not exists pgcrypto;

-- ============================================================
-- PROFILI E RUOLI
-- ============================================================
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  role text not null default 'pending'
    check (role in ('pending', 'admin', 'staff', 'tournament_manager', 'cassa', 'cucina', 'bar')),
  created_at timestamptz not null default now()
);

-- Database creati prima del ruolo Bar: il vincolo va sostituito.
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check
  check (role in ('pending', 'admin', 'staff', 'tournament_manager', 'cassa', 'cucina', 'bar'));

alter table public.profiles enable row level security;
grant select on public.profiles to authenticated;
grant select on public.profiles to service_role;

drop policy if exists "Un utente legge solo il proprio profilo" on public.profiles;
create policy "Un utente legge solo il proprio profilo"
  on public.profiles for select
  using (auth.uid() = id);

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (id, role)
  values (new.id, 'pending')
  on conflict (id) do nothing;
  return new;
end;
$$;

revoke all on function public.handle_new_user() from public;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Crea soltanto i profili eventualmente mancanti, senza cambiare quelli esistenti.
insert into public.profiles (id, role)
select id, 'pending' from auth.users
on conflict (id) do nothing;

-- La sezione ANNUNCI viveva qui. Il componente React è stato rimosso e la
-- feature non tornerà. Policy, indice, constraint e appartenenza alla
-- publication realtime se ne vanno insieme alla tabella.
-- ATTENZIONE: su un database esistente questo elimina gli annunci pubblicati.
-- Vedi supabase/migrations/20260909120000_remove_announcements.sql.
drop table if exists public.announcements;

-- ============================================================
-- PROGRAMMA E IMPOSTAZIONI
-- ============================================================
create table if not exists public.program_slots (
  id uuid primary key default gen_random_uuid(),
  day integer not null default 1 check (day between 1 and 3),
  stage text not null check (stage in ('Stage 1', 'Stage 2')),
  title text not null,
  start_time text not null,
  end_time text not null,
  created_at timestamptz not null default now()
);

create table if not exists public.program_settings (
  id text primary key default 'main',
  days integer not null default 1 check (days between 1 and 3),
  updated_at timestamptz not null default now()
);

insert into public.program_settings (id, days)
values ('main', 1)
on conflict (id) do nothing;

alter table public.program_slots enable row level security;
alter table public.program_settings enable row level security;

do $$
begin
  if not exists (select 1 from pg_constraint where conrelid = 'public.program_slots'::regclass and conname = 'program_slots_title_valid') then
    alter table public.program_slots add constraint program_slots_title_valid
      check (btrim(title) <> '' and length(title) <= 200) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.program_slots'::regclass and conname = 'program_slots_start_time_valid') then
    alter table public.program_slots add constraint program_slots_start_time_valid
      check (start_time ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$') not valid;
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.program_slots'::regclass and conname = 'program_slots_end_time_valid') then
    alter table public.program_slots add constraint program_slots_end_time_valid
      check (end_time ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$') not valid;
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.program_settings'::regclass and conname = 'program_settings_main_only') then
    alter table public.program_settings add constraint program_settings_main_only
      check (id = 'main') not valid;
  end if;
end
$$;

drop policy if exists "Chiunque legge il programma" on public.program_slots;
drop policy if exists "Solo lo staff scrive il programma" on public.program_slots;
drop policy if exists "Solo lo staff modifica il programma" on public.program_slots;
drop policy if exists "Solo lo staff elimina dal programma" on public.program_slots;

create policy "Chiunque legge il programma"
  on public.program_slots for select using (true);
create policy "Solo lo staff scrive il programma"
  on public.program_slots for insert
  with check (exists (select 1 from public.profiles where id = auth.uid() and role in ('staff', 'admin')));
create policy "Solo lo staff modifica il programma"
  on public.program_slots for update
  using (exists (select 1 from public.profiles where id = auth.uid() and role in ('staff', 'admin')))
  with check (exists (select 1 from public.profiles where id = auth.uid() and role in ('staff', 'admin')));
create policy "Solo lo staff elimina dal programma"
  on public.program_slots for delete
  using (exists (select 1 from public.profiles where id = auth.uid() and role in ('staff', 'admin')));

drop policy if exists "Chiunque legge le impostazioni del programma" on public.program_settings;
drop policy if exists "Solo lo staff modifica le impostazioni del programma" on public.program_settings;
drop policy if exists "Solo lo staff inserisce le impostazioni del programma" on public.program_settings;
drop policy if exists "Solo lo staff aggiorna le impostazioni del programma" on public.program_settings;

create policy "Chiunque legge le impostazioni del programma"
  on public.program_settings for select using (true);
create policy "Solo lo staff inserisce le impostazioni del programma"
  on public.program_settings for insert
  with check (id = 'main' and exists (
    select 1 from public.profiles where id = auth.uid() and role in ('staff', 'admin')
  ));
create policy "Solo lo staff aggiorna le impostazioni del programma"
  on public.program_settings for update
  using (exists (select 1 from public.profiles where id = auth.uid() and role in ('staff', 'admin')))
  with check (id = 'main' and exists (
    select 1 from public.profiles where id = auth.uid() and role in ('staff', 'admin')
  ));

create index if not exists program_slots_day_start_idx
  on public.program_slots (day, start_time);
grant select on public.program_slots, public.program_settings to anon, authenticated;
grant insert, update, delete on public.program_slots to authenticated;
grant insert, update on public.program_settings to authenticated;

-- Il tipo restituito è cambiato (void -> jsonb): la firma precedente va eliminata.
drop function if exists public.save_program(integer, jsonb, jsonb, uuid[]);

create or replace function public.save_program(
  p_days integer,
  p_created jsonb default '[]'::jsonb,
  p_updated jsonb default '[]'::jsonb,
  p_deleted uuid[] default '{}'::uuid[]
)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare missing uuid[]; effective_days integer;
begin
  p_created := coalesce(p_created, '[]'::jsonb);
  p_updated := coalesce(p_updated, '[]'::jsonb);
  p_deleted := coalesce(p_deleted, '{}'::uuid[]);
  -- p_days null: il dispositivo non ha cambiato i giorni e non li riporta a un valore vecchio.
  effective_days := coalesce(p_days, (select days from public.program_settings where id = 'main'), 1);
  if effective_days not between 1 and 3 then
    raise exception 'days must be between 1 and 3';
  end if;
  if jsonb_typeof(p_created) <> 'array' or jsonb_typeof(p_updated) <> 'array' then
    raise exception 'created and updated must be arrays';
  end if;
  if exists (
    select 1
    from (
      select elem, true required from jsonb_array_elements(p_created) elem
      union all
      select elem, elem ? 'day' from jsonb_array_elements(p_updated) elem
    ) slot
    where slot.required and (coalesce(slot.elem->>'day', '') !~ '^[1-3]$'
      or case when coalesce(slot.elem->>'day', '') ~ '^[1-3]$'
        then (slot.elem->>'day')::integer > effective_days else false end)
  ) then
    raise exception 'every slot day must fit within the published event days';
  end if;

  if p_days is not null then
    insert into public.program_settings (id, days, updated_at)
    values ('main', p_days, now())
    on conflict (id) do update set days = excluded.days, updated_at = excluded.updated_at;
  end if;

  insert into public.program_slots (id, day, stage, title, start_time, end_time)
  select coalesce((elem->>'id')::uuid, gen_random_uuid()), (elem->>'day')::integer, elem->>'stage',
    btrim(elem->>'title'), elem->>'start_time', elem->>'end_time'
  from jsonb_array_elements(p_created) elem
  on conflict (id) do nothing;

  select coalesce(array_agg(wanted.id), '{}'::uuid[]) into missing
  from (select distinct (elem->>'id')::uuid id from jsonb_array_elements(p_updated) elem) wanted
  where not exists (select 1 from public.program_slots slot where slot.id = wanted.id);

  update public.program_slots slot
  set day = case when elem ? 'day' then (elem->>'day')::integer else slot.day end,
    stage = case when elem ? 'stage' then elem->>'stage' else slot.stage end,
    title = case when elem ? 'title' then btrim(elem->>'title') else slot.title end,
    start_time = case when elem ? 'start_time' then elem->>'start_time' else slot.start_time end,
    end_time = case when elem ? 'end_time' then elem->>'end_time' else slot.end_time end
  from jsonb_array_elements(p_updated) elem
  where slot.id = (elem->>'id')::uuid;

  delete from public.program_slots where id = any(p_deleted);

  -- Chi riduce i giorni non vede gli eventi aggiunti nel frattempo da un altro dispositivo:
  -- nessun evento deve restare in un giorno non più pubblicato.
  if p_days is not null and exists (select 1 from public.program_slots where day > p_days) then
    raise exception 'slots_beyond_days';
  end if;

  return jsonb_build_object('missing', to_jsonb(missing));
end;
$$;

revoke execute on function public.save_program(integer, jsonb, jsonb, uuid[]) from public;
grant execute on function public.save_program(integer, jsonb, jsonb, uuid[]) to authenticated;

-- Vecchia RPC mantenuta per compatibilità con eventuali client non aggiornati.
create or replace function public.bulk_upsert_program_slots(
  p_created jsonb default '[]'::jsonb,
  p_updated jsonb default '[]'::jsonb,
  p_deleted uuid[] default '{}'::uuid[]
)
returns void
language plpgsql
security invoker
set search_path = public
as $$
begin
  perform public.save_program(
    (select days from public.program_settings where id = 'main'),
    p_created, p_updated, p_deleted
  );
end;
$$;

revoke execute on function public.bulk_upsert_program_slots(jsonb, jsonb, uuid[]) from public;
grant execute on function public.bulk_upsert_program_slots(jsonb, jsonb, uuid[]) to authenticated;

-- ============================================================
-- MENU E SCORTE
-- ============================================================
create table if not exists public.menu_items (
  id uuid primary key default gen_random_uuid(),
  category text not null check (category in ('cibo', 'bevande')),
  subcategory text not null,
  name text not null,
  price numeric(6,2) not null default 0,
  available_portions integer check (available_portions is null or available_portions >= 0),
  stock_capacity integer,
  allergens smallint[] not null default '{}'::smallint[],
  created_at timestamptz not null default now()
);

alter table public.menu_items add column if not exists stock_capacity integer;
alter table public.menu_items add column if not exists allergens smallint[] not null default '{}'::smallint[];
alter table public.menu_items add column if not exists subcategory text;
-- Sospensione separata dalla scorta: annullare o far scadere un ordine restituisce le
-- porzioni ma non riapre il prodotto. Vale solo per gli ordini successivi.
alter table public.menu_items add column if not exists suspended boolean not null default false;
update public.menu_items
set subcategory = case
  when category = 'cibo' and lower(name) ~ '(dolce|torta|gelato|dessert|crostata|biscotto|tiramis)' then 'dolci'
  when category = 'cibo' and lower(name) ~ '(patatin|contorno|insalata|verdure|polenta|fritto misto)' then 'contorni'
  when category = 'cibo' and lower(name) ~ '(pasta|risotto|lasagn|gnocc|raviol|tortell|primo)' then 'primi'
  when category = 'cibo' then 'secondi'
  when category = 'bevande' and lower(name) ~ '(birra|lager|ipa|pils|weiss|bionda|rossa)' then 'birre'
  when category = 'bevande' and lower(name) ~ '(vino|prosecco|spumante|rosso|bianco|rosé|rose)' then 'vini'
  when category = 'bevande' and lower(name) ~ '(spritz|cocktail|drink|gin|vodka|rum|amaro|grappa|mojito|negroni)' then 'drinks'
  else 'bevande'
end
where subcategory is null
  or not (
    (category = 'cibo' and subcategory in ('primi', 'secondi', 'contorni', 'dolci', 'furgone'))
    or (category = 'bevande' and subcategory in ('birre', 'vini', 'drinks', 'bevande'))
  );
alter table public.menu_items alter column subcategory set not null;
update public.menu_items
set stock_capacity = available_portions
where stock_capacity is null and available_portions is not null;
alter table public.menu_items enable row level security;

do $$
begin
  if not exists (select 1 from pg_constraint where conrelid = 'public.menu_items'::regclass and conname = 'menu_items_name_valid') then
    alter table public.menu_items add constraint menu_items_name_valid
      check (btrim(name) <> '' and length(name) <= 200) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.menu_items'::regclass and conname = 'menu_items_price_nonnegative') then
    alter table public.menu_items add constraint menu_items_price_nonnegative check (price >= 0) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.menu_items'::regclass and conname = 'menu_items_stock_capacity_nonnegative') then
    alter table public.menu_items add constraint menu_items_stock_capacity_nonnegative
      check (stock_capacity is null or stock_capacity >= 0) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.menu_items'::regclass and conname = 'menu_items_stock_within_capacity') then
    alter table public.menu_items add constraint menu_items_stock_within_capacity
      check (available_portions is null or stock_capacity is null or available_portions <= stock_capacity) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.menu_items'::regclass and conname = 'menu_items_allergens_valid') then
    alter table public.menu_items add constraint menu_items_allergens_valid
      check (allergens <@ array[1,2,3,4,5,6,7,8,9,10,11,12,13,14]::smallint[]) not valid;
  end if;
end
$$;
-- Sottosezioni ammesse (Furgone esterno compreso): sostituito anche nei database esistenti.
alter table public.menu_items drop constraint if exists menu_items_subcategory_valid;
alter table public.menu_items add constraint menu_items_subcategory_valid check (
  (category = 'cibo' and subcategory in ('primi', 'secondi', 'contorni', 'dolci', 'furgone'))
  or (category = 'bevande' and subcategory in ('birre', 'vini', 'drinks', 'bevande'))
);

drop policy if exists "Chiunque legge il menu" on public.menu_items;
drop policy if exists "Solo lo staff scrive il menu" on public.menu_items;
drop policy if exists "Solo lo staff modifica il menu" on public.menu_items;
drop policy if exists "Solo lo staff elimina dal menu" on public.menu_items;

create policy "Chiunque legge il menu"
  on public.menu_items for select using (true);
create policy "Solo lo staff scrive il menu"
  on public.menu_items for insert
  with check (exists (select 1 from public.profiles where id = auth.uid() and role in ('staff', 'cucina', 'admin')));
create policy "Solo lo staff modifica il menu"
  on public.menu_items for update
  using (exists (select 1 from public.profiles where id = auth.uid() and role in ('staff', 'cucina', 'admin')))
  with check (exists (select 1 from public.profiles where id = auth.uid() and role in ('staff', 'cucina', 'admin')));
create policy "Solo lo staff elimina dal menu"
  on public.menu_items for delete
  using (exists (select 1 from public.profiles where id = auth.uid() and role in ('staff', 'cucina', 'admin')));
-- Il bar gestisce le bevande (scorte, prezzi, prodotti) ma non può toccare né
-- spostare in cucina i piatti: ogni riga resta nella categoria "bevande".
drop policy if exists "Il bar scrive le bevande" on public.menu_items;
drop policy if exists "Il bar modifica le bevande" on public.menu_items;
drop policy if exists "Il bar elimina le bevande" on public.menu_items;
create policy "Il bar scrive le bevande"
  on public.menu_items for insert
  with check (category = 'bevande' and exists (select 1 from public.profiles where id = auth.uid() and role = 'bar'));
create policy "Il bar modifica le bevande"
  on public.menu_items for update
  using (category = 'bevande' and exists (select 1 from public.profiles where id = auth.uid() and role = 'bar'))
  with check (category = 'bevande' and exists (select 1 from public.profiles where id = auth.uid() and role = 'bar'));
create policy "Il bar elimina le bevande"
  on public.menu_items for delete
  using (category = 'bevande' and exists (select 1 from public.profiles where id = auth.uid() and role = 'bar'));
grant select on public.menu_items to anon, authenticated;
grant insert, update, delete on public.menu_items to authenticated;

-- Scorta dopo una modifica dello staff: si applica la differenza tra il numero scritto e
-- quello che lo staff vedeva, così le vendite avvenute nel frattempo non vengono sovrascritte.
create or replace function public.menu_stock_after_edit(p_current integer, p_original integer, p_requested integer)
returns integer language sql immutable as $$
  select case
    when p_requested is null then null
    when p_current is null or p_original is null then p_requested
    else greatest(0, p_current + (p_requested - p_original)) end;
$$;
revoke execute on function public.menu_stock_after_edit(integer, integer, integer) from public;
grant execute on function public.menu_stock_after_edit(integer, integer, integer) to authenticated;

-- Il tipo restituito è cambiato (void -> jsonb): la firma precedente va eliminata.
drop function if exists public.bulk_upsert_menu_items(jsonb, jsonb, uuid[]);

create or replace function public.bulk_upsert_menu_items(
  p_created jsonb default '[]'::jsonb,
  p_updated jsonb default '[]'::jsonb,
  p_deleted uuid[] default '{}'::uuid[]
)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
  missing uuid[];
  existing_count integer;
  changed_count integer;
begin
  p_created := coalesce(p_created, '[]'::jsonb);
  p_updated := coalesce(p_updated, '[]'::jsonb);
  p_deleted := coalesce(p_deleted, '{}'::uuid[]);
  if jsonb_typeof(p_created) <> 'array' or jsonb_typeof(p_updated) <> 'array' then
    raise exception 'created and updated must be arrays';
  end if;

  -- L'id scelto dal dispositivo rende ripetibile il salvataggio: un secondo invio non crea doppioni.
  insert into public.menu_items (id, category, subcategory, name, price, available_portions, stock_capacity, allergens)
  select coalesce((elem->>'id')::uuid, gen_random_uuid()),
    elem->>'category', elem->>'subcategory', btrim(elem->>'name'), (elem->>'price')::numeric,
    (elem->>'available_portions')::integer, (elem->>'available_portions')::integer,
    coalesce((select array_agg(value::smallint order by value::smallint)
      from jsonb_array_elements_text(coalesce(elem->'allergens', '[]'::jsonb))), '{}'::smallint[])
  from jsonb_array_elements(p_created) elem
  on conflict (id) do nothing;

  -- Stesso ordine di blocco degli ordini (per id): modifiche, eliminazioni e vendite non si incrociano.
  perform 1 from public.menu_items menu
  where menu.id = any(p_deleted)
    or menu.id in (select (elem->>'id')::uuid from jsonb_array_elements(p_updated) elem)
  order by menu.id
  for update;

  select coalesce(array_agg(wanted.id), '{}'::uuid[]) into missing
  from (select distinct (elem->>'id')::uuid id from jsonb_array_elements(p_updated) elem) wanted
  where not exists (select 1 from public.menu_items menu where menu.id = wanted.id);
  select count(*) into existing_count from public.menu_items menu
  where menu.id in (select (elem->>'id')::uuid from jsonb_array_elements(p_updated) elem);

  -- Ogni dispositivo invia solo i campi che ha cambiato: due modifiche su campi diversi convivono.
  with changed as (
    update public.menu_items menu
    set category = case when edit.elem ? 'category' then edit.elem->>'category' else menu.category end,
      subcategory = case when edit.elem ? 'subcategory' then edit.elem->>'subcategory' else menu.subcategory end,
      name = case when edit.elem ? 'name' then btrim(edit.elem->>'name') else menu.name end,
      price = case when edit.elem ? 'price' then (edit.elem->>'price')::numeric else menu.price end,
      allergens = case when edit.elem ? 'allergens'
        then coalesce((select array_agg(value::smallint order by value::smallint)
          from jsonb_array_elements_text(edit.elem->'allergens')), '{}'::smallint[])
        else menu.allergens end,
      available_portions = case when edit.stock_edit
        then public.menu_stock_after_edit(menu.available_portions, edit.original, edit.requested)
        else menu.available_portions end,
      stock_capacity = case when edit.stock_edit
        then public.menu_stock_after_edit(menu.available_portions, edit.original, edit.requested)
        else menu.stock_capacity end
    from (
      select elem, (elem->>'id')::uuid id,
        (elem ? 'available_portions' and (elem->>'available_portions')::integer
          is distinct from (elem->>'original_available_portions')::integer) stock_edit,
        (elem->>'available_portions')::integer requested,
        (elem->>'original_available_portions')::integer original
      from jsonb_array_elements(p_updated) elem
    ) edit
    where menu.id = edit.id
    returning menu.id
  )
  select count(*) into changed_count from changed;
  -- L'RLS scarta in silenzio le righe non modificabili dal ruolo: qui diventa un errore esplicito.
  if changed_count < existing_count then raise exception 'not_authorized' using errcode = '42501'; end if;

  delete from public.menu_items where id = any(p_deleted);
  if exists (select 1 from public.menu_items where id = any(p_deleted)) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;

  return jsonb_build_object('missing', to_jsonb(missing));
end;
$$;

revoke execute on function public.bulk_upsert_menu_items(jsonb, jsonb, uuid[]) from public;
grant execute on function public.bulk_upsert_menu_items(jsonb, jsonb, uuid[]) to authenticated;

-- ============================================================
-- ORDINI
-- ============================================================
create table if not exists public.order_events (
  id uuid primary key default gen_random_uuid(),
  name text not null default 'Evento corrente',
  opens_at timestamptz not null default now(),
  closes_at timestamptz not null default (now() + interval '3 days'),
  manual_closed boolean not null default true,
  permanently_closed_at timestamptz,
  max_pending_orders integer not null default 100 check (max_pending_orders between 10 and 1000),
  final_report jsonb,
  is_current boolean not null default true,
  created_at timestamptz not null default now(),
  check (closes_at > opens_at)
);

create unique index if not exists order_events_one_current_idx
  on public.order_events (is_current) where is_current;

insert into public.order_events (name, opens_at, closes_at, manual_closed, is_current)
select 'Evento corrente', now(), now() + interval '3 days', true, true
where not exists (select 1 from public.order_events where is_current);

-- Database creati prima del limite a 100 ordini in attesa (prima era 150).
alter table public.order_events alter column max_pending_orders set default 100;
-- Durata dell'evento in serate (1-3): il PDF della situazione incassi ha una parte
-- per ogni serata più il totale.
alter table public.order_events add column if not exists evening_count smallint not null default 1
  constraint order_events_evening_count_check check (evening_count between 1 and 3);
alter table public.order_events enable row level security;
revoke all on public.order_events from anon, authenticated;
grant select on public.order_events to authenticated;

drop policy if exists "Cassa legge gli eventi ordine" on public.order_events;
create policy "Cassa legge gli eventi ordine"
  on public.order_events for select
  using (exists (
    select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')
  ));

create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  queue_number bigint generated always as identity,
  event_id uuid references public.order_events(id),
  display_number bigint,
  alias text,
  notes text,
  items jsonb not null,
  total numeric(7,2) not null,
  status text,
  qr_token_hash text,
  client_request_id uuid,
  claimed_token_hash text,
  claim_expires_at timestamptz,
  created_at timestamptz not null default now(),
  paid_at timestamptz,
  cancelled_at timestamptz,
  delivered_at timestamptz,
  completed_at timestamptz
);

alter table public.orders add column if not exists event_id uuid references public.order_events(id);
alter table public.orders add column if not exists display_number bigint;
alter table public.orders add column if not exists alias text;
alter table public.orders add column if not exists notes text;
alter table public.orders add column if not exists status text;
alter table public.orders add column if not exists qr_token_hash text;
alter table public.orders add column if not exists client_request_id uuid;
alter table public.orders add column if not exists claimed_token_hash text;
alter table public.orders add column if not exists claim_expires_at timestamptz;
alter table public.orders add column if not exists paid_at timestamptz;
alter table public.orders add column if not exists cancelled_at timestamptz;
alter table public.orders add column if not exists delivered_at timestamptz;

update public.orders
set event_id = (select id from public.order_events where is_current limit 1)
where event_id is null;
update public.orders set display_number = queue_number where display_number is null;
update public.orders
set status = case when completed_at is null then 'pagato' else 'consegnato' end,
    paid_at = coalesce(paid_at, created_at),
    delivered_at = case when completed_at is not null then coalesce(delivered_at, completed_at) else delivered_at end
where status is null;

alter table public.orders alter column event_id set not null;
alter table public.orders alter column display_number set not null;
alter table public.orders alter column status set default 'in_attesa_pagamento';
alter table public.orders alter column status set not null;

do $$
begin
  if not exists (select 1 from pg_constraint where conrelid = 'public.orders'::regclass and conname = 'orders_alias_valid') then
    alter table public.orders add constraint orders_alias_valid
      check (alias is null or length(alias) between 2 and 32) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.orders'::regclass and conname = 'orders_notes_valid') then
    alter table public.orders add constraint orders_notes_valid
      check (notes is null or length(notes) <= 300) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.orders'::regclass and conname = 'orders_pending_identity_valid') then
    alter table public.orders add constraint orders_pending_identity_valid
      check (status <> 'in_attesa_pagamento' or (qr_token_hash is not null and client_request_id is not null)) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.orders'::regclass and conname = 'orders_claim_pair_valid') then
    alter table public.orders add constraint orders_claim_pair_valid check (
      (claimed_token_hash is null) = (claim_expires_at is null)
      and (claimed_token_hash is null or status = 'in_attesa_pagamento')
    ) not valid;
  end if;
end
$$;

-- Lo stato globale resta semplice; il dettaglio vive nelle righe di evasione.
alter table public.orders drop constraint if exists orders_status_valid;
alter table public.orders add constraint orders_status_valid
  check (status in ('in_attesa_pagamento', 'pagato', 'ritiro_parziale', 'consegnato', 'annullato'));

alter table public.orders enable row level security;

drop policy if exists "Cassa e cucina leggono gli ordini" on public.orders;
drop policy if exists "La cassa legge solo gli ordini da pagare" on public.orders;
drop policy if exists "La cucina legge solo gli ordini pagati" on public.orders;
drop policy if exists "Solo la cassa crea ordini" on public.orders;
drop policy if exists "Solo admin inserisce ordini direttamente" on public.orders;
drop policy if exists "Solo la cucina aggiorna gli ordini" on public.orders;

-- I ruoli operativi condividono la tabella, ma non lo stesso flusso dati:
-- la cassa vede esclusivamente ciò che deve ancora essere pagato; la cucina
-- esclusivamente ciò che la cassa ha già confermato. Anon non riceve alcun
-- grant sulla tabella e conosce un ordine solo tramite il risultato della RPC
-- di invio. Le RPC di modifica applicano inoltre un controllo ruolo proprio.
create policy "La cucina legge solo gli ordini pagati"
  on public.orders for select
  using (
    status = 'pagato'
    and exists (select 1 from public.profiles where id = auth.uid() and role in ('cucina', 'admin'))
  );
create unique index if not exists orders_queue_number_idx on public.orders (queue_number);
create unique index if not exists orders_event_display_number_idx on public.orders (event_id, display_number);
create unique index if not exists orders_event_request_idx
  on public.orders (event_id, client_request_id) where client_request_id is not null;
-- Il QR deve identificare un solo ordine. Il nome nuovo evita che una
-- precedente versione non-univoca dell'indice renda questa migrazione un no-op.
create unique index if not exists orders_qr_token_hash_unique_idx
  on public.orders (qr_token_hash) where qr_token_hash is not null;
drop index if exists public.orders_qr_token_hash_idx;
create index if not exists orders_active_queue_idx
  on public.orders (event_id, status, display_number)
  where status in ('in_attesa_pagamento', 'pagato');
revoke insert, update, delete on public.orders from authenticated;
grant select on public.orders to authenticated;

drop trigger if exists protect_order_updates on public.orders;
drop function if exists public.protect_order_updates();
drop function if exists public.create_order(jsonb);

create schema if not exists lag_private;
revoke all on schema lag_private from public, anon, authenticated;
grant usage on schema lag_private to authenticated;

-- Block legacy writers during the backfill and switch to the new allocator in the same transaction.
lock table public.order_events in exclusive mode;
create table if not exists lag_private.order_event_numbers (
  event_id uuid primary key references public.order_events(id) on delete cascade,
  last_number integer not null check (last_number >= 0)
);
alter table lag_private.order_event_numbers enable row level security;
revoke all on lag_private.order_event_numbers from public, anon, authenticated;

insert into lag_private.order_event_numbers (event_id, last_number)
select event.id, coalesce(max(orders.display_number), 0)
from public.order_events event
left join public.orders orders on orders.event_id = event.id
where not exists (select 1 from lag_private.order_event_numbers numbers where numbers.event_id = event.id)
group by event.id
on conflict (event_id) do nothing;

create or replace function lag_private.allocate_order_number(p_event_id uuid)
returns integer language sql set search_path = '' as $$
  insert into lag_private.order_event_numbers as numbers (event_id, last_number)
  values (p_event_id, 1)
  on conflict (event_id) do update set last_number = numbers.last_number + 1
  returning last_number;
$$;
revoke execute on function lag_private.allocate_order_number(uuid) from public, anon, authenticated;

-- One capacity lock per event, only for operations that can change the kitchen queue.
create or replace function lag_private.lock_kitchen_capacity(p_event_id uuid)
returns void language sql set search_path = '' as $$
  select pg_advisory_xact_lock(hashtext('lag_kitchen_capacity'), hashtext(p_event_id::text));
$$;
revoke execute on function lag_private.lock_kitchen_capacity(uuid) from public, anon, authenticated;

-- Projection and cleanup share the same reservation and retention rules.
create or replace function lag_private.pending_order_expired(p_order_id uuid, p_created_at timestamptz, p_at timestamptz)
returns boolean language plpgsql stable set search_path = '' as $$
begin
  return p_created_at <= p_at - interval '60 minutes' and not exists (
    select 1 from public.order_claim_devices where order_id = p_order_id and expires_at > p_at
  );
end;
$$;
revoke execute on function lag_private.pending_order_expired(uuid, timestamptz, timestamptz) from public, anon, authenticated;

create or replace function lag_private.effective_order_status(p_order_id uuid, p_status text, p_created_at timestamptz)
returns text language sql stable set search_path = '' as $$
  select case when p_status = 'in_attesa_pagamento'
    and lag_private.pending_order_expired(p_order_id, p_created_at, statement_timestamp())
    then 'annullato' else p_status end;
$$;
revoke execute on function lag_private.effective_order_status(uuid, text, timestamptz) from public, anon, authenticated;

create or replace function lag_private.order_personal_data_expired(p_status text, p_delivered_at timestamptz)
returns boolean language sql stable set search_path = '' as $$
  select p_status = 'annullato'
    or (p_status = 'consegnato' and coalesce(p_delivered_at <= statement_timestamp() - interval '5 minutes', false));
$$;
revoke execute on function lag_private.order_personal_data_expired(text, timestamptz) from public, anon, authenticated;

create or replace function lag_private.check_public_order_admission(
  p_event_id uuid, p_pending_limit integer, p_recovery_hash text
)
returns void language plpgsql set search_path = '' as $$
begin
  if (select count(*) from public.orders o where o.event_id=p_event_id and o.status='in_attesa_pagamento'
    and not lag_private.pending_order_expired(o.id, o.created_at, clock_timestamp())) >= p_pending_limit
    then raise exception 'capacity_reached'; end if;
  if p_recovery_hash is not null and (select count(*) from public.orders
    where recovery_token_hash=p_recovery_hash and created_at > now()-interval '1 minute') >= 3
    then raise exception 'public_order_rate_limit'; end if;
end;
$$;
revoke execute on function lag_private.check_public_order_admission(uuid, integer, text) from public, anon, authenticated;

create or replace function public.apply_order_stock(p_old_items jsonb, p_new_items jsonb)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  delta_row record;
  menu_row record;
  unavailable_names text[] := '{}'::text[];
begin
  for delta_row in
    with old_lines as (
      select (line->>'id')::uuid id, sum((line->>'qty')::integer)::integer qty
      from jsonb_array_elements(coalesce(p_old_items, '[]'::jsonb)) line group by 1
    ), new_lines as (
      select (line->>'id')::uuid id, sum((line->>'qty')::integer)::integer qty
      from jsonb_array_elements(coalesce(p_new_items, '[]'::jsonb)) line group by 1
    )
    select coalesce(n.id, o.id) id,
      coalesce(n.qty, 0) - coalesce(o.qty, 0) delta
    from old_lines o full join new_lines n on n.id = o.id
    order by 1
  loop
    select name, available_portions, suspended into menu_row
    from public.menu_items where id = delta_row.id for update;
    if not found then
      -- Prodotto eliminato dal menu: chi restituisce scorte prosegue con gli altri prodotti.
      if delta_row.delta > 0 then raise exception 'unknown_menu_item'; end if;
      continue;
    end if;
    if delta_row.delta > 0 and (menu_row.suspended
      or (menu_row.available_portions is not null and menu_row.available_portions < delta_row.delta)) then
      unavailable_names := array_append(unavailable_names, menu_row.name);
    end if;
  end loop;

  if cardinality(unavailable_names) > 0 then
    raise exception 'stock_unavailable:%', array_to_string(unavailable_names, ', ');
  end if;

  with old_lines as (
    select (line->>'id')::uuid id, sum((line->>'qty')::integer)::integer qty
    from jsonb_array_elements(coalesce(p_old_items, '[]'::jsonb)) line group by 1
  ), new_lines as (
    select (line->>'id')::uuid id, sum((line->>'qty')::integer)::integer qty
    from jsonb_array_elements(coalesce(p_new_items, '[]'::jsonb)) line group by 1
  ), deltas as (
    select coalesce(n.id, o.id) id, coalesce(n.qty, 0) - coalesce(o.qty, 0) delta
    from old_lines o full join new_lines n on n.id = o.id
  )
  update public.menu_items menu
  set stock_capacity = case
      when menu.available_portions is not null and menu.stock_capacity is not null and deltas.delta < 0
        then greatest(menu.stock_capacity, menu.available_portions - deltas.delta)
      else menu.stock_capacity end,
    available_portions = case when menu.available_portions is null then null
      else menu.available_portions - deltas.delta end
  from deltas where menu.id = deltas.id and deltas.delta <> 0;
end;
$$;

revoke execute on function public.apply_order_stock(jsonb, jsonb) from public, anon, authenticated;

-- Release one bounded batch, skipping orders in use by cashiers.
create or replace function public.expire_unpaid_orders()
returns integer language plpgsql security definer set search_path = '' as $$
declare
  current_event uuid;
  candidates uuid[];
  expired uuid[];
  reserved_items jsonb;
  cutoff timestamptz := clock_timestamp();
begin
  if not pg_try_advisory_xact_lock(hashtext('lag_order_maintenance'), 1) then return 0; end if;
  select id into current_event from public.order_events
  where is_current and permanently_closed_at is null for share skip locked;
  if not found then return 0; end if;

  select array(
    select o.id from public.orders o
    where o.event_id = current_event and o.status = 'in_attesa_pagamento'
      and o.created_at <= cutoff - interval '60 minutes'
      and lag_private.pending_order_expired(o.id, o.created_at, cutoff)
    order by o.created_at, o.id limit 50 for update of o skip locked
  ) into candidates;

  -- Recheck leases in a new statement after acquiring order locks.
  select array_agg(o.id) into expired from public.orders o
  where o.id = any(candidates) and lag_private.pending_order_expired(o.id, o.created_at, clock_timestamp());
  if expired is null then return 0; end if;

  select coalesce(jsonb_agg(line), '[]'::jsonb) into reserved_items
  from public.orders o cross join lateral jsonb_array_elements(o.items) as lines(line)
  where o.id = any(expired);
  perform public.apply_order_stock(reserved_items, '[]'::jsonb);
  update public.orders set status = 'annullato', cancelled_at = clock_timestamp(), alias = null, notes = null,
    claimed_token_hash = null, claim_expires_at = null
  where id = any(expired);
  delete from public.order_claim_devices where order_id = any(expired);
  return cardinality(expired);
end;
$$;
revoke execute on function public.expire_unpaid_orders() from public, anon, authenticated;
create index if not exists orders_pending_expiry_idx on public.orders(event_id,created_at)
  where status='in_attesa_pagamento';

create or replace function public.purge_completed_order_personal_data()
returns void language plpgsql security definer set search_path = '' as $$
begin
  with batch as (
    select id from public.orders
    where (alias is not null or notes is not null)
      and (status = 'annullato' or (status = 'consegnato' and delivered_at <= statement_timestamp() - interval '5 minutes'))
    order by status, delivered_at, id limit 200 for update skip locked
  )
  update public.orders o set alias = null, notes = null from batch where o.id = batch.id;

  with batch as (
    select order_id, device_hash from public.order_claim_devices
    where expires_at <= statement_timestamp()
    order by expires_at, order_id, device_hash limit 200 for update skip locked
  )
  delete from public.order_claim_devices c using batch
  where c.order_id = batch.order_id and c.device_hash = batch.device_hash;
end;
$$;
revoke execute on function public.purge_completed_order_personal_data() from public,anon,authenticated;
create index if not exists orders_personal_data_cleanup_idx on public.orders(status,delivered_at)
 where alias is not null or notes is not null;

create or replace function public.get_ordering_status()
returns jsonb
language plpgsql stable
security definer
set search_path = public
as $$
declare
  event_row public.order_events%rowtype;
  pending_count integer;
  reason text;
begin
  select * into event_row from public.order_events where is_current limit 1;
  if not found then return jsonb_build_object('accepting', false, 'reason', 'no_event'); end if;
  select count(*) into pending_count from public.orders o
    where o.event_id = event_row.id and o.status = 'in_attesa_pagamento'
      and not lag_private.pending_order_expired(o.id, o.created_at, statement_timestamp());
  reason := case
    when event_row.permanently_closed_at is not null then 'event_closed'
    when event_row.manual_closed then 'ordering_paused'
    when now() < event_row.opens_at then 'not_open_yet'
    when now() > event_row.closes_at then 'ordering_closed'
    when pending_count >= event_row.max_pending_orders then 'capacity_reached'
    else null end;
  return jsonb_build_object(
    'accepting', reason is null,
    'reason', reason,
    'event_id', event_row.id,
    'event_name', event_row.name,
    'opens_at', event_row.opens_at,
    'closes_at', event_row.closes_at,
    'reservation_minutes', 60, 'max_item_quantity', 25, 'max_order_quantity', 60
  );
end;
$$;

revoke execute on function public.get_ordering_status() from public;
grant execute on function public.get_ordering_status() to anon, authenticated;

alter table public.orders add column if not exists recovery_token_hash text;
alter table public.orders add column if not exists recovery_request_id uuid;
create index if not exists orders_recovery_idx on public.orders(recovery_token_hash,created_at,id) where recovery_token_hash is not null;
create or replace function public.recovery_order_qr(p_token text,p_request uuid)
returns text language sql immutable set search_path=public as $$
 select substr(h,1,8)||'-'||substr(h,9,4)||'-4'||substr(h,14,3)||'-8'||substr(h,18,3)||'-'||substr(h,21,12)
 from (select encode(extensions.hmac(p_request::text,p_token,'sha256'),'hex') h) derived;
$$;
revoke execute on function public.recovery_order_qr(text,uuid) from public,anon,authenticated;

-- Il token QR è una credenziale ad alta entropia conservata nel browser.
-- Permette al cliente anonimo di leggere soltanto lo stato del proprio ordine,
-- senza concedere accesso diretto alla tabella orders o ai dati di altri clienti.
drop function if exists public.get_public_order_status(text);

-- API di cassa ritirate (sostituite dalle RPC per postazione): eliminate, non solo revocate.
drop function if exists public.claim_order(uuid, text);
drop function if exists public.claim_order_by_qr(text, text);
drop function if exists public.release_order_claim(uuid, text);
drop function if exists public.update_claimed_order(uuid, text, text, text, jsonb);
drop function if exists public.cancel_claimed_order(uuid, text);
drop function if exists public.pay_claimed_order(uuid, text);
drop function if exists public.deliver_order(uuid);
drop function if exists public.deliver_order_by_qr(text);

create or replace function public.get_order_event_admin_state()
returns jsonb
language plpgsql stable
security definer
set search_path = public
as $$
declare event_row public.order_events%rowtype; pending_count integer;
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  select * into event_row from public.order_events where is_current limit 1;
  select count(*) into pending_count from public.orders o
    where o.event_id = event_row.id and o.status = 'in_attesa_pagamento'
      and not lag_private.pending_order_expired(o.id, o.created_at, statement_timestamp());
  return to_jsonb(event_row) || jsonb_build_object('pending_count', pending_count);
end;
$$;

revoke execute on function public.get_order_event_admin_state() from public;
grant execute on function public.get_order_event_admin_state() to authenticated;

-- Nuovo parametro: le firme vecchie vanno eliminate, altrimenti resterebbero come overload.
drop function if exists public.update_order_event(text, timestamptz, timestamptz, integer);

create or replace function public.update_order_event(
  p_name text, p_opens_at timestamptz, p_closes_at timestamptz, p_max_pending_orders integer,
  p_evening_count integer default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare event_row public.order_events%rowtype;
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if btrim(coalesce(p_name, '')) = '' or length(p_name) > 100
    or p_opens_at is null or p_closes_at is null or p_max_pending_orders is null
    or p_closes_at <= p_opens_at or p_max_pending_orders not between 10 and 1000
    or p_evening_count not between 1 and 3 then
    raise exception 'invalid_event_settings';
  end if;
  -- Senza p_evening_count (client non aggiornato) la durata resta quella salvata.
  update public.order_events set name = btrim(p_name), opens_at = p_opens_at,
    closes_at = p_closes_at, max_pending_orders = p_max_pending_orders,
    evening_count = coalesce(p_evening_count, evening_count)
  where is_current and permanently_closed_at is null returning * into event_row;
  if not found then raise exception 'event_closed'; end if;
  return to_jsonb(event_row);
end;
$$;

revoke execute on function public.update_order_event(text, timestamptz, timestamptz, integer, integer) from public;
grant execute on function public.update_order_event(text, timestamptz, timestamptz, integer, integer) to authenticated;

create or replace function public.set_ordering_paused(p_paused boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  update public.order_events set manual_closed = p_paused
  where is_current and permanently_closed_at is null;
  if not found then raise exception 'event_closed'; end if;
end;
$$;

revoke execute on function public.set_ordering_paused(boolean) from public;
grant execute on function public.set_ordering_paused(boolean) to authenticated;

alter table public.orders add column if not exists report_status text;

create or replace function public.get_order_event_report()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare report jsonb;
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  select event_row.final_report || jsonb_build_object(
    'orders', coalesce(jsonb_agg(jsonb_build_object(
      'number', orders_row.display_number,
      'created_at', orders_row.created_at,
      'paid_at', orders_row.paid_at,
      'status', coalesce(orders_row.report_status, orders_row.status),
      'items', orders_row.items,
      'total', orders_row.total
    ) order by orders_row.display_number) filter (where orders_row.id is not null), '[]'::jsonb)
  ) into report
  from public.order_events event_row
  left join public.orders orders_row on orders_row.event_id = event_row.id
  where event_row.is_current
  group by event_row.id, event_row.final_report;
  return report;
end;
$$;

revoke execute on function public.get_order_event_report() from public;
grant execute on function public.get_order_event_report() to authenticated;

drop function if exists public.create_next_order_event(text, timestamptz, timestamptz, integer);

create or replace function public.create_next_order_event(
  p_name text, p_opens_at timestamptz, p_closes_at timestamptz, p_max_pending_orders integer default 100,
  p_evening_count integer default 1
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare event_row public.order_events%rowtype;
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if exists (select 1 from public.order_events where is_current and permanently_closed_at is null) then
    raise exception 'current_event_not_closed';
  end if;
  if btrim(coalesce(p_name, '')) = '' or p_closes_at <= p_opens_at
    or p_max_pending_orders not between 10 and 1000
    or p_evening_count is null or p_evening_count not between 1 and 3 then
    raise exception 'invalid_event_settings';
  end if;
  update public.order_events set is_current = false where is_current;
  insert into public.order_events (name, opens_at, closes_at, max_pending_orders, evening_count, is_current)
  values (btrim(p_name), p_opens_at, p_closes_at, p_max_pending_orders, p_evening_count, true)
  returning * into event_row;
  return to_jsonb(event_row);
end;
$$;

revoke execute on function public.create_next_order_event(text, timestamptz, timestamptz, integer, integer) from public;
grant execute on function public.create_next_order_event(text, timestamptz, timestamptz, integer, integer) to authenticated;

-- ============================================================
-- NOTIFICHE WEB PUSH
-- ============================================================
-- Gli endpoint Push sono credenziali tecniche del dispositivo: nessun client
-- può leggerli direttamente. La registrazione pubblica passa soltanto dalla
-- RPC validata; l'invio e la pulizia sono affidati alla Edge Function con
-- service_role, mai al browser del gestore.
create table if not exists public.push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  endpoint text not null,
  p256dh text not null,
  auth text not null,
  source text not null default 'tournament',
  user_agent text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index if not exists push_subscriptions_endpoint_idx
  on public.push_subscriptions (endpoint);

alter table public.push_subscriptions enable row level security;
revoke all on public.push_subscriptions from public, anon, authenticated;
grant select, delete on public.push_subscriptions to service_role;

alter table public.push_subscriptions drop constraint if exists push_subscriptions_values_valid;
alter table public.push_subscriptions add constraint push_subscriptions_values_valid check (
  endpoint ~ '^https://[^[:space:]]+$'
  and length(endpoint) between 28 and 2048
  and p256dh ~ '^[A-Za-z0-9_-]{80,120}$'
  and auth ~ '^[A-Za-z0-9_-]{16,64}$'
  and source = 'tournament'
  and (user_agent is null or length(user_agent) <= 500)
) not valid;

create table if not exists public.push_broadcasts (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind = 'tournament'),
  title text not null check (length(title) between 2 and 80),
  message text not null check (length(message) between 2 and 240),
  sent_by uuid references auth.users(id) on delete set null,
  subscriber_count integer not null default 0 check (subscriber_count >= 0),
  success_count integer not null default 0 check (success_count >= 0),
  failure_count integer not null default 0 check (failure_count >= 0),
  created_at timestamptz not null default now()
);

-- Notifiche solo del torneo: sostituito anche nei database creati con gli annunci.
alter table public.push_broadcasts drop constraint if exists push_broadcasts_kind_check;
alter table public.push_broadcasts add constraint push_broadcasts_kind_check check (kind = 'tournament');
alter table public.push_broadcasts enable row level security;
revoke all on public.push_broadcasts from public, anon, authenticated;
grant select on public.push_broadcasts to authenticated;
grant insert on public.push_broadcasts to service_role;

drop policy if exists "Gestori leggono lo storico notifiche" on public.push_broadcasts;
create policy "Gestori leggono lo storico notifiche"
  on public.push_broadcasts for select
  using (exists (
    select 1 from public.profiles
    where id = auth.uid() and role in ('tournament_manager', 'admin')
  ));

create or replace function public.valid_push_endpoint(p_endpoint text)
returns boolean language sql immutable set search_path=public as $$
 select coalesce(length(p_endpoint) between 28 and 2048
  and p_endpoint ~* '^https://(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|web\.push\.apple\.com|[a-z0-9-]+\.notify\.windows\.com)/[^[:space:]#]+$'
  and position(chr(92) in p_endpoint)=0,false);
$$;
revoke execute on function public.valid_push_endpoint(text) from public,anon,authenticated;

create or replace function public.upsert_push_subscription(
  p_endpoint text,
  p_p256dh text,
  p_auth text,
  p_source text,
  p_user_agent text default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare subscription_id uuid; subscription_count integer;
begin
  if not public.valid_push_endpoint(p_endpoint)
    or length(p_endpoint) not between 28 and 2048
    or p_p256dh is null or p_p256dh !~ '^[A-Za-z0-9_-]{87}$'
    or p_auth is null or p_auth !~ '^[A-Za-z0-9_-]{22}$'
    or p_source is distinct from 'tournament'
    or length(coalesce(p_user_agent, '')) > 500 then
    raise exception 'invalid_push_subscription';
  end if;

  if octet_length(decode(translate(p_p256dh,'-_','+/') || '=', 'base64')) <> 65
    or get_byte(decode(translate(p_p256dh,'-_','+/') || '=', 'base64'),0) <> 4
    or octet_length(decode(translate(p_auth,'-_','+/') || '==','base64')) <> 16 then
    raise exception 'invalid_push_subscription';
  end if;
  -- Mantiene atomico il limite anche se molti telefoni si registrano nello
  -- stesso istante; non interferisce con gli altri lock applicativi.
  perform pg_advisory_xact_lock(hashtext('lag_push_subscriptions_capacity'));
  if not exists (select 1 from public.push_subscriptions where endpoint = p_endpoint) then
    select count(*) into subscription_count from public.push_subscriptions;
    if subscription_count >= 5000 then raise exception 'push_capacity_reached'; end if;
  end if;

  insert into public.push_subscriptions (endpoint, p256dh, auth, source, user_agent)
  values (p_endpoint, p_p256dh, p_auth, p_source, nullif(p_user_agent, ''))
  on conflict (endpoint) do update set
    p256dh = excluded.p256dh,
    auth = excluded.auth,
    source = excluded.source,
    user_agent = excluded.user_agent,
    updated_at = now()
  returning id into subscription_id;
  return subscription_id;
end;
$$;

-- Solo il gateway (Edge function con verifica Turnstile) può registrare iscrizioni.
revoke execute on function public.upsert_push_subscription(text,text,text,text,text) from public,anon,authenticated;
grant execute on function public.upsert_push_subscription(text,text,text,text,text) to service_role;

create or replace function public.get_push_subscription_count()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare result integer;
begin
  if not exists (
    select 1 from public.profiles
    where id = auth.uid() and role in ('tournament_manager', 'admin')
  ) then raise exception 'not_authorized' using errcode = '42501'; end if;
  select count(*) into result from public.push_subscriptions;
  return result;
end;
$$;

revoke execute on function public.get_push_subscription_count() from public;
grant execute on function public.get_push_subscription_count() to authenticated;

-- ============================================================
-- TORNEO
-- ============================================================
create table if not exists public.tournament_state (
  id text primary key default 'main',
  size integer not null default 8,
  teams jsonb not null default '["Squadra 1","Squadra 2","Squadra 3","Squadra 4","Squadra 5","Squadra 6","Squadra 7","Squadra 8"]'::jsonb,
  matches jsonb not null default '{}'::jsonb,
  overrides jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);

insert into public.tournament_state (id)
values ('main')
on conflict (id) do nothing;

alter table public.tournament_state enable row level security;

do $$
begin
  if not exists (select 1 from pg_constraint where conrelid = 'public.tournament_state'::regclass and conname = 'tournament_state_main_only') then
    alter table public.tournament_state add constraint tournament_state_main_only check (id = 'main') not valid;
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.tournament_state'::regclass and conname = 'tournament_state_size_allowed') then
    alter table public.tournament_state add constraint tournament_state_size_allowed check (size in (8, 16, 32, 64)) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.tournament_state'::regclass and conname = 'tournament_state_json_valid') then
    alter table public.tournament_state add constraint tournament_state_json_valid check (
      jsonb_typeof(teams) = 'array' and jsonb_typeof(matches) = 'object'
      and jsonb_typeof(overrides) = 'object'
    ) not valid;
  end if;
end
$$;

drop policy if exists "Chiunque legge il torneo" on public.tournament_state;
drop policy if exists "Solo tournament_manager pubblica il torneo" on public.tournament_state;
drop policy if exists "Solo tournament_manager inserisce il torneo" on public.tournament_state;
drop policy if exists "Solo tournament_manager aggiorna il torneo" on public.tournament_state;

create policy "Chiunque legge il torneo"
  on public.tournament_state for select using (true);
create policy "Solo tournament_manager inserisce il torneo"
  on public.tournament_state for insert
  with check (id = 'main' and exists (
    select 1 from public.profiles where id = auth.uid() and role in ('tournament_manager', 'admin')
  ));
create policy "Solo tournament_manager aggiorna il torneo"
  on public.tournament_state for update
  using (exists (
    select 1 from public.profiles where id = auth.uid() and role in ('tournament_manager', 'admin')
  ))
  with check (id = 'main' and exists (
    select 1 from public.profiles where id = auth.uid() and role in ('tournament_manager', 'admin')
  ));
grant select on public.tournament_state to anon, authenticated;
grant insert, update on public.tournament_state to authenticated;

-- Copie di sicurezza create prima di cambiare la struttura del tabellone
-- o di ripristinare una versione precedente. Non sono mai pubbliche.
create table if not exists public.tournament_snapshots (
  id uuid primary key default gen_random_uuid(),
  size integer not null,
  teams jsonb not null,
  matches jsonb not null,
  overrides jsonb not null,
  reason text not null,
  target_size integer,
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  constraint tournament_snapshots_size_allowed check (size in (8, 16, 32, 64)),
  constraint tournament_snapshots_target_size_allowed check (target_size is null or target_size in (8, 16, 32, 64)),
  constraint tournament_snapshots_reason_allowed check (reason in ('size_change', 'restore')),
  constraint tournament_snapshots_json_valid check (
    jsonb_typeof(teams) = 'array'
    and jsonb_array_length(teams) = size
    and jsonb_typeof(matches) = 'object'
    and jsonb_typeof(overrides) = 'object'
  )
);

create index if not exists tournament_snapshots_created_at_idx
  on public.tournament_snapshots (created_at desc);

alter table public.tournament_snapshots enable row level security;

drop policy if exists "Gestori leggono gli snapshot torneo" on public.tournament_snapshots;
drop policy if exists "Gestori archiviano gli snapshot torneo" on public.tournament_snapshots;

create policy "Gestori leggono gli snapshot torneo"
  on public.tournament_snapshots for select
  using (exists (
    select 1 from public.profiles
    where id = auth.uid() and role in ('tournament_manager', 'admin')
  ));

create policy "Gestori archiviano gli snapshot torneo"
  on public.tournament_snapshots for insert
  with check (
    created_by = auth.uid()
    and exists (
      select 1 from public.profiles
      where id = auth.uid() and role in ('tournament_manager', 'admin')
    )
  );

revoke all on public.tournament_snapshots from public, anon, authenticated;
grant select, insert on public.tournament_snapshots to authenticated;

-- ============================================================
-- REALTIME
-- ============================================================
do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'program_slots') then
    alter publication supabase_realtime add table public.program_slots;
  end if;
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'menu_items') then
    alter publication supabase_realtime add table public.menu_items;
  end if;
end
$$;

-- Il client deve conoscere la sottosezione per mostrare e instradare ogni voce.
create or replace function public.get_ordering_catalog()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare status_payload jsonb; catalog jsonb;
begin
  status_payload := public.get_ordering_status();
  if not coalesce((status_payload->>'accepting')::boolean, false) then
    return status_payload || jsonb_build_object('items', '[]'::jsonb);
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', id, 'category', category, 'subcategory', subcategory,
    'name', name, 'price', price, 'available_portions', available_portions,
    'stock_capacity', stock_capacity, 'allergens', to_jsonb(allergens), 'suspended', suspended
  ) order by category, subcategory, name), '[]'::jsonb)
  into catalog from public.menu_items;
  return status_payload || jsonb_build_object('items', catalog);
end;
$$;
revoke execute on function public.get_ordering_catalog() from public;
grant execute on function public.get_ordering_catalog() to anon, authenticated;

create table if not exists public.order_claim_devices (
  order_id uuid not null references public.orders(id) on delete cascade,
  station text not null check (station in ('cassa_1', 'cassa_2', 'cassa_3', 'cassa_4', 'cassa_5')),
  device_hash text not null check (device_hash ~ '^[a-f0-9]{64}$'),
  expires_at timestamptz not null,
  primary key (order_id, device_hash)
);
create index if not exists order_claim_devices_active_idx
  on public.order_claim_devices (order_id, expires_at);
create index if not exists order_claim_devices_expiry_idx
  on public.order_claim_devices (expires_at);

alter table public.order_claim_devices enable row level security;
revoke all on public.order_claim_devices from public, anon, authenticated;

create table if not exists public.order_fulfillment_items (
  order_id uuid not null references public.orders(id) on delete cascade,
  menu_item_id uuid not null,
  name text not null,
  category text not null check (category in ('cibo', 'bevande')),
  subcategory text not null,
  station text not null check (station in ('primi', 'secondi', 'contorni', 'dolci', 'furgone', 'birre', 'drinks', 'bar')),
  quantity integer not null check (quantity > 0),
  delivered_quantity integer not null default 0 check (delivered_quantity >= 0 and delivered_quantity <= quantity),
  primary key (order_id, menu_item_id)
);
create index if not exists order_fulfillment_station_idx
  on public.order_fulfillment_items (station, order_id)
  where delivered_quantity < quantity;
alter table public.order_fulfillment_items enable row level security;
revoke all on public.order_fulfillment_items from public, anon, authenticated;

create table if not exists public.fulfillment_deliveries (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  station text not null check (station in ('primi', 'secondi', 'contorni', 'dolci', 'furgone', 'birre', 'drinks', 'bar')),
  quantities jsonb not null check (jsonb_typeof(quantities) = 'array'),
  delivered_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  reversed_at timestamptz,
  reversed_by uuid references auth.users(id)
);
create index if not exists fulfillment_deliveries_recent_idx
  on public.fulfillment_deliveries (station, created_at desc)
  where reversed_at is null;
alter table public.fulfillment_deliveries enable row level security;
revoke all on public.fulfillment_deliveries from public, anon, authenticated;

create or replace function public.normalize_order_items(p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare normalized jsonb;
begin
  if p_items is null or jsonb_typeof(p_items) <> 'array'
    or jsonb_array_length(p_items) = 0 or jsonb_array_length(p_items) > 100 then
    raise exception 'invalid_order_items';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_items) line
    where jsonb_typeof(line) <> 'object'
      or coalesce(line->>'id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
      or coalesce(line->>'qty', '') !~ '^[1-9][0-9]*$'
      or case when coalesce(line->>'qty', '') ~ '^[1-9][0-9]*$'
        then (line->>'qty')::numeric > 999 else false end
  ) then raise exception 'invalid_order_items'; end if;

  with requested as (
    select (line->>'id')::uuid id, sum((line->>'qty')::integer)::integer qty
    from jsonb_array_elements(p_items) line group by (line->>'id')::uuid
  )
  select jsonb_agg(jsonb_build_object(
    'id', menu.id, 'name', menu.name, 'category', menu.category,
    'subcategory', menu.subcategory, 'allergens', to_jsonb(menu.allergens),
    'qty', requested.qty, 'price', menu.price
  ) order by menu.category, menu.subcategory, menu.name, menu.id)
  into normalized from requested join public.menu_items menu on menu.id = requested.id;

  if normalized is null or jsonb_array_length(normalized) <> (
    select count(distinct (line->>'id')) from jsonb_array_elements(p_items) line
  ) then raise exception 'unknown_menu_item'; end if;
  return normalized;
end;
$$;
revoke execute on function public.normalize_order_items(jsonb) from public, anon, authenticated;

create or replace function public.seed_order_fulfillment(p_order_id uuid, p_items jsonb)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.order_fulfillment_items (
    order_id, menu_item_id, name, category, subcategory, station, quantity
  )
  select p_order_id, (line->>'id')::uuid, line->>'name', line->>'category',
    coalesce(line->>'subcategory', menu.subcategory,
      case line->>'category' when 'cibo' then 'secondi' else 'bevande' end),
    case coalesce(line->>'subcategory', menu.subcategory,
      case line->>'category' when 'cibo' then 'secondi' else 'bevande' end)
      when 'vini' then 'bar' when 'bevande' then 'bar'
      else coalesce(line->>'subcategory', menu.subcategory,
        case line->>'category' when 'cibo' then 'secondi' else 'bevande' end) end,
    (line->>'qty')::integer
  from jsonb_array_elements(p_items) line
  left join public.menu_items menu on menu.id = (line->>'id')::uuid
  on conflict (order_id, menu_item_id) do nothing;
end;
$$;
revoke execute on function public.seed_order_fulfillment(uuid, jsonb) from public, anon, authenticated;

-- Recupera eventuali ordini già pagati prima della migrazione.
do $$
declare existing_order record;
begin
  for existing_order in select id, items from public.orders where status in ('pagato', 'ritiro_parziale') loop
    perform public.seed_order_fulfillment(existing_order.id, existing_order.items);
  end loop;
end
$$;

create or replace function public.get_cashier_pending_orders()
returns jsonb
language plpgsql stable
security definer
set search_path = public
as $$
declare result jsonb;
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(to_jsonb(queue_row) order by queue_row.created_at), '[]'::jsonb)
  into result from (
    select orders_row.id, orders_row.event_id, orders_row.display_number,
      orders_row.alias, orders_row.total, orders_row.created_at, orders_row.status,
      claim.station as claimed_station, claim.expires_at as claim_expires_at
    from public.orders orders_row
    left join lateral (
      select min(station) station, max(expires_at) expires_at
      from public.order_claim_devices
      where order_id = orders_row.id and expires_at > statement_timestamp()
    ) claim on true
    join public.order_events e on e.id = orders_row.event_id
    where e.is_current and e.permanently_closed_at is null and orders_row.status = 'in_attesa_pagamento'
      and (orders_row.created_at > statement_timestamp() - interval '60 minutes' or claim.expires_at is not null)
  ) queue_row;
  return result;
end;
$$;
revoke execute on function public.get_cashier_pending_orders() from public;
grant execute on function public.get_cashier_pending_orders() to authenticated;

create or replace function public.claim_order_by_qr_for_station(
  p_qr_token text, p_station text, p_device_id text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare target_id uuid;
begin
  if p_qr_token is null or length(p_qr_token) not between 32 and 80 then raise exception 'invalid_qr_token'; end if;
  select id into target_id from public.orders
  where qr_token_hash = encode(extensions.digest(p_qr_token, 'sha256'), 'hex')
    and status = 'in_attesa_pagamento';
  if target_id is null then raise exception 'order_not_available'; end if;
  return public.claim_order_for_station(target_id, p_station, p_device_id);
end;
$$;
revoke execute on function public.claim_order_by_qr_for_station(text, text, text) from public;
grant execute on function public.claim_order_by_qr_for_station(text, text, text) to authenticated;

create or replace function public.release_order_for_station(
  p_order_id uuid, p_station text, p_device_id text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  -- Serialize release with a claim renewal or payment of this order.
  perform 1 from public.orders where id=p_order_id for update;
  delete from public.order_claim_devices
  where order_id = p_order_id and station = p_station
    and device_hash = encode(extensions.digest(p_device_id, 'sha256'), 'hex');
end;
$$;
revoke execute on function public.release_order_for_station(uuid, text, text) from public;
grant execute on function public.release_order_for_station(uuid, text, text) to authenticated;

create or replace function public.force_release_order(p_order_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  -- Serialize release with a claim renewal or payment of this order.
  perform 1 from public.orders where id=p_order_id for update;
  delete from public.order_claim_devices where order_id = p_order_id;
end;
$$;
revoke execute on function public.force_release_order(uuid) from public;
grant execute on function public.force_release_order(uuid) to authenticated;

create or replace function public.cancel_order_for_station(
  p_order_id uuid, p_station text, p_device_id text
)
returns void
language plpgsql security definer set search_path = public as $$
declare order_row public.orders%rowtype; device_hash_value text;
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  device_hash_value := encode(extensions.digest(p_device_id, 'sha256'), 'hex');
  perform public.lock_open_order_event(p_order_id);
  select * into order_row from public.orders where id = p_order_id for update;
  if not found or order_row.status <> 'in_attesa_pagamento' or not exists (
    select 1 from public.order_claim_devices claims where claims.order_id = p_order_id
      and claims.station = p_station and claims.device_hash = device_hash_value and claims.expires_at > now()
  ) then raise exception 'claim_lost'; end if;
  perform public.apply_order_stock(order_row.items, '[]'::jsonb);
  update public.orders set status = 'annullato', cancelled_at = now(), alias = null, notes = null where id = p_order_id;
  delete from public.order_claim_devices where order_id = p_order_id;
end;
$$;
revoke execute on function public.cancel_order_for_station(uuid, text, text) from public;
grant execute on function public.cancel_order_for_station(uuid, text, text) to authenticated;

create or replace function public.fulfillment_station_allowed(p_station text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles where id = auth.uid() and (
      role = 'admin'
      or (role = 'cucina' and p_station in ('cucina', 'primi', 'secondi', 'contorni', 'dolci', 'furgone'))
      or (role = 'bar' and p_station in ('birre', 'drinks', 'bar'))
    )
  );
$$;
revoke execute on function public.fulfillment_station_allowed(text) from public, anon, authenticated;

-- All order mutations lock the event before the order, then delivery/stock rows.

create or replace function public.get_recent_fulfillment_deliveries(p_station text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare result jsonb;
begin
  if not public.fulfillment_station_allowed(p_station) then raise exception 'not_authorized' using errcode = '42501'; end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', delivery.id, 'order_id', delivery.order_id,
    'display_number', orders_row.display_number, 'alias', case when not lag_private.order_personal_data_expired(orders_row.status, orders_row.delivered_at)
      then orders_row.alias end,
    'station', delivery.station, 'quantities', delivery.quantities,
    'created_at', delivery.created_at, 'can_undo', delivery.created_at > now() - interval '5 minutes'
  ) order by delivery.created_at desc), '[]'::jsonb) into result
  from public.fulfillment_deliveries delivery
  join public.orders orders_row on orders_row.id = delivery.order_id
  where delivery.station = p_station and delivery.reversed_at is null
    and delivery.created_at > now() - interval '30 minutes';
  return result;
end;
$$;
revoke execute on function public.get_recent_fulfillment_deliveries(text) from public;
grant execute on function public.get_recent_fulfillment_deliveries(text) to authenticated;

-- Gli ordini creati d'emergenza in cassa entrano sempre nelle code di ritiro.

-- I ruoli di evasione leggono gli ordini attivi tramite le RPC filtrate.
drop policy if exists "La cucina legge solo gli ordini pagati" on public.orders;
drop policy if exists "Le postazioni leggono gli ordini in preparazione" on public.orders;
create policy "Le postazioni leggono gli ordini in preparazione"
  on public.orders for select using (
    status in ('pagato', 'ritiro_parziale', 'consegnato')
    and exists (select 1 from public.profiles where id = auth.uid() and role in ('cucina', 'bar', 'admin'))
  );

-- Pulisce i vecchi claim; il nuovo flusso usa sessioni per dispositivo.
update public.orders set claimed_token_hash = null, claim_expires_at = null
where claimed_token_hash is not null or claim_expires_at is not null;

create or replace function public.close_order_event()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare event_row public.order_events%rowtype; report jsonb;
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  select * into event_row from public.order_events where is_current for update;
  if not found then raise exception 'no_event'; end if;
  if event_row.permanently_closed_at is not null then return public.get_order_event_report(); end if;

  -- Completa l'ordine globale dei lock evento -> ordini -> menu. Le altre RPC
  -- mutanti mantengono un lock condiviso sull'evento finché hanno finito.
  perform 1 from public.orders
  where event_id = event_row.id order by id for update;
  -- Prodotti in ordine di id, come apply_order_stock e bulk_upsert_menu_items: un update
  -- diretto li bloccherebbe nell'ordine fisico e si incrocerebbe con una modifica del menu.
  perform 1 from public.menu_items
  where id in (
    select (line->>'id')::uuid from public.orders orders_row
    cross join lateral jsonb_array_elements(orders_row.items) line
    where orders_row.event_id = event_row.id and orders_row.status = 'in_attesa_pagamento')
  order by id for update;

  with reserved as (
    select (line->>'id')::uuid id, sum((line->>'qty')::integer)::integer qty
    from public.orders orders_row
    cross join lateral jsonb_array_elements(orders_row.items) line
    where orders_row.event_id = event_row.id and orders_row.status = 'in_attesa_pagamento'
    group by 1
  )
  update public.menu_items menu set
    stock_capacity = case
      when menu.available_portions is not null and menu.stock_capacity is not null
        then greatest(menu.stock_capacity, menu.available_portions + reserved.qty)
      else menu.stock_capacity end,
    available_portions = case
      when menu.available_portions is null then null else menu.available_portions + reserved.qty end
  from reserved where menu.id = reserved.id;

  select jsonb_build_object(
    'event_id', event_row.id,
    'event_name', event_row.name,
    'closed_at', now(),
    'summary', jsonb_build_object(
      'orders_total', count(*),
      'orders_paid', count(*) filter (where status in ('pagato', 'ritiro_parziale', 'consegnato')),
      'orders_cancelled', count(*) filter (where status = 'annullato'),
      'orders_abandoned', count(*) filter (where status = 'in_attesa_pagamento'),
      'revenue_total', coalesce(sum(total) filter (where status in ('pagato', 'ritiro_parziale', 'consegnato')), 0)
    ),
    'products', coalesce((
      select jsonb_agg(product order by product->>'name') from (
        select jsonb_build_object(
          'id', line->>'id', 'name', line->>'name', 'category', line->>'category',
          'quantity', sum((line->>'qty')::integer),
          'revenue', sum((line->>'qty')::integer * (line->>'price')::numeric)
        ) product
        from public.orders paid_order
        cross join lateral jsonb_array_elements(paid_order.items) line
        where paid_order.event_id = event_row.id and paid_order.status in ('pagato', 'ritiro_parziale', 'consegnato')
        group by line->>'id', line->>'name', line->>'category'
      ) products_rows
    ), '[]'::jsonb),
    'orders', coalesce(jsonb_agg(jsonb_build_object(
      'number', display_number, 'created_at', created_at, 'paid_at', paid_at,
      'status', case when status = 'in_attesa_pagamento' then 'abbandonato' else status end,
      'items', items, 'total', total
    ) order by display_number), '[]'::jsonb)
  ) into report from public.orders where event_id = event_row.id;

  update public.orders set
    report_status = case when status = 'in_attesa_pagamento' then 'abbandonato' else status end,
    status = case
      when status = 'in_attesa_pagamento' then 'annullato'
      when status in ('pagato', 'ritiro_parziale') then 'consegnato'
      else status end,
    cancelled_at = case when status = 'in_attesa_pagamento' then now() else cancelled_at end,
    delivered_at = case when status in ('pagato', 'ritiro_parziale') then now() else delivered_at end,
    completed_at = case when status in ('pagato', 'ritiro_parziale') then now() else completed_at end,
    alias = null, notes = null, qr_token_hash = null, client_request_id = null,
    claimed_token_hash = null, claim_expires_at = null
  where event_id = event_row.id;
  update public.order_events set permanently_closed_at = now(), manual_closed = true,
    final_report = report - 'orders' where id = event_row.id;
  return report;
end;
$$;

revoke execute on function public.close_order_event() from public;
grant execute on function public.close_order_event() to authenticated;

-- Corregge riferimenti ambigui rilevati dal lint PostgreSQL.

create or replace function public.get_low_stock_items()
returns table (id uuid, name text, remaining integer, available integer)
language plpgsql
security invoker
set search_path = public
as $$
begin
  if not exists (
    select 1 from public.profiles profile
    where profile.id = auth.uid() and profile.role in ('cucina', 'admin')
  ) then
    raise exception 'not authorized to read stock warnings' using errcode = '42501';
  end if;
  return query
    select menu.id, menu.name, menu.available_portions, menu.stock_capacity
    from public.menu_items menu
    where menu.available_portions is not null and menu.stock_capacity is not null
      and menu.available_portions <= ceil(menu.stock_capacity * 0.2)
    order by menu.available_portions, menu.name;
end;
$$;
revoke execute on function public.get_low_stock_items() from public;
grant execute on function public.get_low_stock_items() to authenticated;

create or replace function public.get_cashier_claims()
returns jsonb language plpgsql security definer set search_path=public as $$
declare result jsonb;
begin
 if not exists(select 1 from public.profiles where id=auth.uid() and role in ('cassa','admin')) then
  raise exception 'not_authorized' using errcode='42501';
 end if;
 select coalesce(jsonb_agg(to_jsonb(c)),'[]'::jsonb) into result from (
  select claims.order_id, min(claims.station) claimed_station, max(claims.expires_at) claim_expires_at
  from public.order_claim_devices claims join public.orders o on o.id=claims.order_id
  where claims.expires_at>now() and o.status='in_attesa_pagamento' group by claims.order_id
 ) c;
 return result;
end;
$$;
revoke execute on function public.get_cashier_claims() from public,anon;
grant execute on function public.get_cashier_claims() to authenticated;

alter table public.tournament_state add column if not exists revision bigint not null default 0;
revoke insert,update,delete on public.tournament_state from anon,authenticated;

-- Full rows contain unnecessary cross-area data; staff use filtered RPCs.
drop policy if exists "La cucina legge solo gli ordini pagati" on public.orders;
drop policy if exists "Le postazioni leggono gli ordini in preparazione" on public.orders;
drop policy if exists "Admin leggono gli ordini operativi" on public.orders;
create policy "Admin leggono gli ordini operativi" on public.orders for select
 using (exists(select 1 from public.profiles where id=auth.uid() and role='admin'));

alter table public.push_broadcasts add column if not exists completed_at timestamptz default now();
alter table public.push_broadcasts add column if not exists lease_token uuid;
alter table public.push_broadcasts add column if not exists lease_until timestamptz;
create table if not exists public.push_broadcast_deliveries (
 broadcast_id uuid not null references public.push_broadcasts(id) on delete cascade,
 subscription_id uuid not null,
 status text not null default 'pending' check(status in ('pending','sending','sent','failed','unknown')),
 primary key(broadcast_id,subscription_id)
);
alter table public.push_broadcast_deliveries enable row level security;
revoke all on public.push_broadcast_deliveries from public,anon,authenticated;
create index if not exists push_delivery_pending_idx on public.push_broadcast_deliveries(broadcast_id,status);

create or replace function public.claim_push_broadcast(p_id uuid,p_sender uuid,p_kind text,p_title text,p_message text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare job public.push_broadcasts%rowtype; batch jsonb; lease uuid:=gen_random_uuid();
begin
 -- Solo notifiche del torneo: la sezione annunci è stata rimossa con le sue notifiche.
 if p_kind<>'tournament' or not exists(select 1 from public.profiles where id=p_sender and role in ('admin','tournament_manager')) then
  raise exception 'not_authorized' using errcode='42501';
 end if;
 perform pg_advisory_xact_lock(hashtext('lag_push_job_creation'));
 select * into job from public.push_broadcasts where id=p_id for update;
 if not found then
  if exists(select 1 from public.push_broadcasts where sent_by=p_sender and
   (completed_at is null or created_at>now()-interval '1 minute')) then raise exception 'broadcast_already_pending_or_rate_limited'; end if;
  insert into public.push_broadcasts(id,kind,title,message,sent_by,completed_at)
   values(p_id,p_kind,p_title,p_message,p_sender,null) returning * into job;
  insert into public.push_broadcast_deliveries(broadcast_id,subscription_id)
   select p_id,id from public.push_subscriptions;
  update public.push_broadcasts set subscriber_count=(select count(*) from public.push_broadcast_deliveries where broadcast_id=p_id)
   where id=p_id returning * into job;
 end if;
 if job.sent_by is distinct from p_sender or job.kind<>p_kind or job.title<>p_title or job.message<>p_message then raise exception 'broadcast_conflict'; end if;
 if job.completed_at is not null then return jsonb_build_object('completed',true,'batch','[]'::jsonb,'subscribers',job.subscriber_count,'sent',job.success_count,'failed',job.failure_count); end if;
 if job.lease_until>now() then raise exception 'broadcast_busy'; end if;
 -- Never blindly resend an interrupted attempt: its delivery may already have succeeded.
 update public.push_broadcast_deliveries set status='unknown' where broadcast_id=p_id and status='sending';
 with next_batch as (
  select subscription_id from public.push_broadcast_deliveries where broadcast_id=p_id and status='pending'
   order by subscription_id limit 25 for update
 ), claimed as (
  update public.push_broadcast_deliveries d set status='sending' from next_batch n
   where d.broadcast_id=p_id and d.subscription_id=n.subscription_id returning d.subscription_id
 )
 select coalesce(jsonb_agg(jsonb_build_object('id',c.subscription_id,'endpoint',s.endpoint,'p256dh',s.p256dh,'auth',s.auth)),'[]'::jsonb)
 into batch from claimed c left join public.push_subscriptions s on s.id=c.subscription_id;
 update public.push_broadcasts set lease_token=lease,lease_until=now()+interval '90 seconds' where id=p_id;
 return jsonb_build_object('completed',false,'batch',batch,'lease',lease,'subscribers',job.subscriber_count);
end;
$$;
revoke execute on function public.claim_push_broadcast(uuid,uuid,text,text,text) from public,anon,authenticated;
grant execute on function public.claim_push_broadcast(uuid,uuid,text,text,text) to service_role;

create or replace function public.finish_push_batch(p_id uuid,p_lease uuid,p_results jsonb)
returns jsonb language plpgsql security definer set search_path=public as $$
declare job public.push_broadcasts%rowtype; sent integer; failed integer; uncertain integer; remaining integer;
begin
 select * into job from public.push_broadcasts where id=p_id for update;
 if not found or job.lease_token is distinct from p_lease then raise exception 'broadcast_lease_lost'; end if;
 update public.push_broadcast_deliveries d set status=case when (r->>'delivered')::boolean then 'sent' else 'failed' end
 from jsonb_array_elements(p_results) r where d.broadcast_id=p_id and d.subscription_id=(r->>'id')::uuid and d.status='sending';
 select count(*) filter(where status='sent'), count(*) filter(where status in ('failed','unknown')),
  count(*) filter(where status='unknown'),count(*) filter(where status in ('pending','sending'))
 into sent,failed,uncertain,remaining from public.push_broadcast_deliveries where broadcast_id=p_id;
 update public.push_broadcasts set success_count=sent,failure_count=failed,lease_until=null,
  completed_at=case when remaining=0 then now() else null end where id=p_id;
 return jsonb_build_object('broadcast_id',p_id,'completed',remaining=0,'subscribers',job.subscriber_count,'sent',sent,'failed',failed,'uncertain',uncertain,'removed',0);
end;
$$;
revoke execute on function public.finish_push_batch(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.finish_push_batch(uuid,uuid,jsonb) to service_role;

create or replace function public.get_my_pending_push_broadcast()
returns jsonb language sql security definer set search_path=public as $$
 select to_jsonb(j) - 'lease_token' - 'lease_until' from public.push_broadcasts j
 where j.sent_by=auth.uid() and j.completed_at is null order by j.created_at desc limit 1;
$$;
revoke execute on function public.get_my_pending_push_broadcast() from public,anon;
grant execute on function public.get_my_pending_push_broadcast() to authenticated;

create or replace function public.recover_order_history(p_token text,p_before uuid default null)
returns jsonb language plpgsql stable security definer set search_path=public as $$
declare token_hash text; result jsonb;
begin
 if p_token is null or p_token !~ '^[A-Za-z0-9_-]{43}$' then raise exception 'invalid_recovery_token'; end if;
 token_hash:=encode(extensions.digest(p_token,'sha256'),'hex');
 select coalesce(jsonb_agg(to_jsonb(page) order by page.created_at desc,page.order_id desc),'[]'::jsonb) into result from (
  select o.id order_id, o.event_id, e.name event_name, o.display_number,
    coalesce(case when not privacy.hidden then o.alias end, 'Ordine #' || o.display_number) alias,
    case when not privacy.hidden then o.notes end notes, o.items, o.total, effective.status, o.created_at,
    o.preparation_mode, o.kitchen_state,
    public.recovery_order_qr(p_token,o.recovery_request_id) qr_token,e.permanently_closed_at event_closed_at
  from public.orders o join public.order_events e on e.id=o.event_id
  cross join lateral (select lag_private.effective_order_status(o.id, o.status, o.created_at) status) effective
  cross join lateral (select lag_private.order_personal_data_expired(effective.status, o.delivered_at) hidden) privacy
  where o.recovery_token_hash=token_hash and o.recovery_request_id is not null
    and (p_before is null or (o.created_at,o.id)<(select created_at,id from public.orders where id=p_before and recovery_token_hash=token_hash))
  order by o.created_at desc,o.id desc limit 50
 ) page;
 return result;
end;
$$;
revoke execute on function public.recover_order_history(text,uuid) from public;
grant execute on function public.recover_order_history(text,uuid) to anon,authenticated;

create or replace function public.has_push_subscription(p_endpoint text,p_auth text)
returns boolean language sql stable security definer set search_path=public as $$
  select exists(select 1 from public.push_subscriptions where endpoint=p_endpoint and auth=p_auth);
$$;
revoke execute on function public.has_push_subscription(text,text) from public;
grant execute on function public.has_push_subscription(text,text) to anon,authenticated;

-- Deferred preparation and shared kitchen admission (100 slots).

alter table public.orders add column if not exists preparation_mode text not null default 'immediate' check(preparation_mode in ('immediate','deferred'));
alter table public.orders add column if not exists kitchen_state text not null default 'none';
alter table public.orders drop constraint if exists orders_kitchen_state_check;
alter table public.orders add constraint orders_kitchen_state_check
  check (kitchen_state in ('none', 'reserved', 'dormant', 'waiting', 'active', 'parked', 'done'));
alter table public.orders add column if not exists kitchen_requested_at timestamptz;
alter table public.orders add column if not exists kitchen_started_at timestamptz;
create index if not exists orders_kitchen_queue_idx on public.orders(event_id,kitchen_state,kitchen_requested_at,id);
-- Existing paid food orders keep their place; nothing is cancelled during upgrade.
update public.orders o set kitchen_state='active',kitchen_requested_at=paid_at,kitchen_started_at=paid_at
where kitchen_state='none' and status in ('pagato','ritiro_parziale')
and exists(select 1 from public.order_fulfillment_items f where f.order_id=o.id and f.category='cibo' and f.delivered_quantity<f.quantity);

create or replace function public.kitchen_occupied(p_event_id uuid,p_exclude uuid default null)
returns integer language sql stable security definer set search_path=public as $$
 select count(*)::integer from public.orders o where o.event_id=p_event_id
 and (p_exclude is null or o.id<>p_exclude)
 and ((o.kitchen_state='active' and o.status in ('pagato','ritiro_parziale')
       and exists(select 1 from public.order_fulfillment_items f where f.order_id=o.id and f.category='cibo' and f.delivered_quantity<f.quantity))
   or (o.kitchen_state='reserved' and o.status='in_attesa_pagamento'
       and exists(select 1 from public.order_claim_devices c where c.order_id=o.id and c.expires_at>now())));
$$;
revoke execute on function public.kitchen_occupied(uuid,uuid) from public,anon,authenticated;

create or replace function public.promote_kitchen_waiting(p_event_id uuid)
returns void language plpgsql security definer set search_path=public as $$
declare free_slots integer;
begin
 if not exists(select 1 from public.orders where event_id=p_event_id and kitchen_state='waiting' and status in ('pagato','ritiro_parziale')) then return; end if;
 perform 1 from public.order_events where id=p_event_id and is_current and permanently_closed_at is null for share;
 if not found then return; end if;
 perform lag_private.lock_kitchen_capacity(p_event_id);
 free_slots:=greatest(0,100-public.kitchen_occupied(p_event_id));
 if free_slots=0 then return; end if;
 update public.orders set kitchen_state='active',kitchen_started_at=now()
 where id in (select id from public.orders where event_id=p_event_id and kitchen_state='waiting'
   and status in ('pagato','ritiro_parziale') order by kitchen_requested_at,id limit free_slots for update);
end;
$$;
revoke execute on function public.promote_kitchen_waiting(uuid) from public,anon,authenticated;

create or replace function public.set_order_preparation(p_order_id uuid,p_station text,p_device_id text,p_mode text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare target public.orders%rowtype; has_food boolean;
begin
 if not exists(select 1 from public.profiles where id=auth.uid() and role in ('admin','cassa')) then
  raise exception 'not_authorized' using errcode='42501'; end if;
 if p_mode is null or p_mode not in ('immediate','deferred') then raise exception 'invalid_preparation_mode'; end if;
 perform public.lock_open_order_event(p_order_id);
 select * into target from public.orders where id=p_order_id for update;
 if not found or target.status<>'in_attesa_pagamento' or not exists(select 1 from public.order_claim_devices
   where order_id=p_order_id and station=p_station and device_hash=encode(extensions.digest(p_device_id,'sha256'),'hex') and expires_at>clock_timestamp())
 then raise exception 'claim_lost'; end if;
 has_food:=exists(select 1 from jsonb_array_elements(target.items) i where i->>'category'='cibo');
 -- Preserve an already reserved slot; new reservations follow paid customers waiting.
 if has_food then perform public.promote_kitchen_waiting(target.event_id); end if;
 update public.orders set preparation_mode=case when has_food then p_mode else 'immediate' end,
  kitchen_state=case when not has_food then 'none' when p_mode='deferred' then 'dormant'
    when public.kitchen_occupied(target.event_id,p_order_id)<100 then 'reserved' else 'none' end
 where id=p_order_id returning * into target;
 return to_jsonb(target)-'qr_token_hash'-'claimed_token_hash'-'client_request_id'-'recovery_token_hash'-'recovery_request_id';
end;
$$;
revoke execute on function public.set_order_preparation(uuid,text,text,text) from public;
grant execute on function public.set_order_preparation(uuid,text,text,text) to authenticated;

create or replace function public.activate_kitchen_order(p_order_id uuid,p_station text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare target public.orders%rowtype;
begin
 if p_station is null or p_station not in ('cucina','primi','secondi','contorni','dolci','furgone') or not public.fulfillment_station_allowed(p_station)
 then raise exception 'not_authorized' using errcode='42501'; end if;
 perform public.lock_open_order_event(p_order_id);
 select * into target from public.orders where id=p_order_id for update;
 if not found or target.status not in ('pagato','ritiro_parziale') or not exists(
   select 1 from public.order_fulfillment_items where order_id=p_order_id and category='cibo'
   and delivered_quantity<quantity and (p_station='cucina' or station=p_station))
 then raise exception 'order_not_available'; end if;
 if target.kitchen_state='dormant' then
   update public.orders set kitchen_state='waiting',kitchen_requested_at=clock_timestamp() where id=p_order_id;
 end if;
 perform public.promote_kitchen_waiting(target.event_id);
 select * into target from public.orders where id=p_order_id;
 return jsonb_build_object('order_id',target.id,'kitchen_state',target.kitchen_state);
end;
$$;
revoke execute on function public.activate_kitchen_order(uuid,text) from public;
grant execute on function public.activate_kitchen_order(uuid,text) to authenticated;

create or replace function public.reconcile_kitchen_order(p_order_id uuid)
returns void language plpgsql security definer set search_path=public as $$
declare target public.orders%rowtype;
begin
 select * into target from public.orders where id=p_order_id;
 if not exists(select 1 from public.order_fulfillment_items where order_id=p_order_id and category='cibo') then return; end if;
 if not exists(select 1 from public.order_fulfillment_items where order_id=p_order_id and category='cibo' and delivered_quantity<quantity) then
   update public.orders set kitchen_state='done' where id=p_order_id;
 elsif target.kitchen_state='done' then
   -- An undo restores quantities but cannot overfill the kitchen.
   update public.orders set kitchen_state='waiting',kitchen_requested_at=clock_timestamp(),kitchen_started_at=null where id=p_order_id;
 end if;
 perform public.promote_kitchen_waiting(target.event_id);
end;
$$;
revoke execute on function public.reconcile_kitchen_order(uuid) from public,anon,authenticated;

-- Versioni precedenti di submit_public_order: la prima era eseguibile da anon senza
-- verifica Turnstile e restava attiva sui database aggiornati con questo file.
drop function if exists public.submit_public_order(text,text,jsonb,uuid,text,text);
drop function if exists public.submit_public_order(text,text,jsonb,uuid,text,text,uuid);
drop function if exists public.submit_public_order(text,text,jsonb,uuid,text,text,uuid,text);
drop function if exists public.submit_public_order(text,text,jsonb,uuid,text,text,uuid,text,text);
drop function if exists public.create_counter_order(text,text,jsonb);
create or replace function public.lock_open_order_event(p_order_id uuid)
returns void language plpgsql security definer set search_path=public as $$
declare order_event uuid; has_food boolean;
begin
  -- Lifecycle lock first, kitchen capacity second (for orders with food), order row last.
  select e.id, o.items @> '[{"category":"cibo"}]'::jsonb into order_event, has_food
  from public.order_events e join public.orders o on o.event_id=e.id
  where o.id=p_order_id and e.is_current and e.permanently_closed_at is null for share of e;
  if not found then raise exception 'event_closed'; end if;
  if has_food then perform lag_private.lock_kitchen_capacity(order_event); end if;
end;
$$;
revoke execute on function public.lock_open_order_event(uuid) from public,anon,authenticated;

create or replace function public.submit_public_order(
  p_alias text,
  p_notes text,
  p_items jsonb,
  p_client_request_id uuid,
  p_qr_token text,
  p_bot_field text default '',
  p_expected_event_id uuid default null,
  p_recovery_token text default null,
  p_preparation_mode text default 'immediate',
  p_expected_total numeric default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  event_row public.order_events%rowtype;
  existing_order public.orders%rowtype;
  normalized jsonb;
  calculated_total numeric;
  next_number integer;
  recovery_hash text;
  stored_mode text;
  effective_status text;
  hide_details boolean;
begin
  if p_preparation_mode is null or p_preparation_mode not in ('immediate','deferred') then raise exception 'invalid_preparation_mode'; end if;
  if p_recovery_token is not null and (p_recovery_token !~ '^[A-Za-z0-9_-]{43}$'
    or p_qr_token is distinct from public.recovery_order_qr(p_recovery_token,p_client_request_id)) then
    raise exception 'invalid_recovery_token';
  end if;
  if coalesce(p_bot_field, '') <> '' then raise exception 'invalid_request'; end if;
  if p_alias is null or length(btrim(p_alias)) not between 2 and 32
    or btrim(p_alias) !~ '^[[:alnum:]][[:alnum:] _-]*$' then
    raise exception 'invalid_alias';
  end if;
  if length(coalesce(p_notes, '')) > 300 then raise exception 'notes_too_long'; end if;
  if p_client_request_id is null then raise exception 'invalid_client_request_id'; end if;
  if p_qr_token is null or length(p_qr_token) not between 32 and 80 then raise exception 'invalid_qr_token'; end if;

  select * into event_row from public.order_events where is_current for share;
  if not found then raise exception 'no_event'; end if;
  if p_expected_event_id is not null and p_expected_event_id <> event_row.id then raise exception 'event_changed'; end if;

  -- Duplicate requests wait only for their own receipt, before acquiring product locks.
  perform pg_advisory_xact_lock(hashtext('lag_public_order_request'),
    hashtext(event_row.id::text || ':' || p_client_request_id::text));
  select * into existing_order from public.orders
  where event_id = event_row.id and client_request_id = p_client_request_id;
  if found then
    if existing_order.qr_token_hash is distinct from encode(extensions.digest(p_qr_token, 'sha256'), 'hex') then
      raise exception 'request_id_conflict';
    end if;
    effective_status := lag_private.effective_order_status(existing_order.id, existing_order.status, existing_order.created_at);
    hide_details := lag_private.order_personal_data_expired(effective_status, existing_order.delivered_at);
    return jsonb_build_object(
      'event_id', event_row.id, 'event_name', event_row.name,
      'order_id', existing_order.id, 'display_number', existing_order.display_number,
      'status', effective_status, 'alias', coalesce(case when not hide_details then existing_order.alias end,
        'Ordine #' || existing_order.display_number),
      'notes', case when not hide_details then existing_order.notes end,
      'preparation_mode',existing_order.preparation_mode,'kitchen_state',existing_order.kitchen_state,
      'items', existing_order.items, 'total', existing_order.total, 'qr_token', p_qr_token
    );
  end if;

  if event_row.permanently_closed_at is not null then raise exception 'event_closed'; end if;
  if event_row.manual_closed then raise exception 'ordering_paused'; end if;
  if now() < event_row.opens_at then raise exception 'not_open_yet'; end if;
  if now() > event_row.closes_at then raise exception 'ordering_closed'; end if;
  recovery_hash := encode(extensions.digest(p_recovery_token, 'sha256'), 'hex');
  -- Fast rejection when a cap is already full. The final check runs after allocation.
  perform lag_private.check_public_order_admission(event_row.id, event_row.max_pending_orders, recovery_hash);

  normalized := public.normalize_order_items(p_items);
  if exists (select 1 from jsonb_array_elements(normalized) line where (line->>'qty')::integer > 25)
    or (select sum((line->>'qty')::integer) from jsonb_array_elements(normalized) line) > 60 then
    raise exception 'public_order_quantity_limit';
  end if;
  select sum((line->>'price')::numeric * (line->>'qty')::integer)
    into calculated_total from jsonb_array_elements(normalized) line;
  if calculated_total > 99999.99 then raise exception 'order_total_too_high'; end if;
  -- Il cliente ha confermato un totale: se un prezzo è cambiato nel frattempo lo deve rivedere.
  if p_expected_total is not null and round(p_expected_total, 2) <> calculated_total then
    raise exception 'price_changed';
  end if;
  perform public.apply_order_stock('[]'::jsonb, normalized);
  stored_mode := case when exists(select 1 from jsonb_array_elements(normalized) i where i->>'category'='cibo')
    then p_preparation_mode else 'immediate' end;
  -- The counter serializes only final admission and insertion. Rejection rolls back number and stock.
  next_number := lag_private.allocate_order_number(event_row.id);
  perform lag_private.check_public_order_admission(event_row.id, event_row.max_pending_orders, recovery_hash);

  insert into public.orders (
    event_id, display_number, alias, notes, items, total, status,
    qr_token_hash, client_request_id, recovery_token_hash, recovery_request_id, preparation_mode
  ) values (
    event_row.id, next_number, btrim(p_alias), nullif(btrim(coalesce(p_notes, '')), ''),
    normalized, calculated_total::numeric(7,2), 'in_attesa_pagamento',
    encode(extensions.digest(p_qr_token, 'sha256'), 'hex'), p_client_request_id,
    recovery_hash,
    case when p_recovery_token is not null then p_client_request_id end,
    stored_mode
  ) returning id into existing_order.id;

  return jsonb_build_object(
    'event_id', event_row.id, 'event_name', event_row.name,
    'order_id', existing_order.id, 'display_number', next_number,
    'status', 'in_attesa_pagamento', 'alias', btrim(p_alias), 'notes', nullif(btrim(coalesce(p_notes, '')), ''),
    'preparation_mode',stored_mode,'kitchen_state','none',
    'items', normalized, 'total', calculated_total, 'qr_token', p_qr_token
  );
end;
$$;

create or replace function public.claim_order_for_station(
  p_order_id uuid, p_station text, p_device_id text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare order_row public.orders%rowtype; device_hash_value text; active_station text; claimed_at timestamptz;
begin
  if not exists (select 1 from public.profiles profile where profile.id = auth.uid() and profile.role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if p_station is null or p_station !~ '^cassa_[1-5]$' then raise exception 'invalid_station'; end if;
  if p_device_id is null or length(p_device_id) not between 32 and 80 then raise exception 'invalid_device'; end if;
  perform public.lock_open_order_event(p_order_id);
  device_hash_value := encode(extensions.digest(p_device_id, 'sha256'), 'hex');
  select * into order_row from public.orders where id = p_order_id for update;
  if not found or order_row.status <> 'in_attesa_pagamento' then raise exception 'order_not_available'; end if;
  claimed_at := clock_timestamp();
  delete from public.order_claim_devices where order_id=p_order_id and expires_at <= claimed_at;
  if lag_private.pending_order_expired(order_row.id, order_row.created_at, claimed_at) then raise exception 'reservation_expired'; end if;
  select claims.station into active_station from public.order_claim_devices claims
    where claims.order_id = p_order_id and claims.expires_at > claimed_at limit 1;
  if active_station is not null and active_station <> p_station then raise exception 'order_already_claimed'; end if;
  insert into public.order_claim_devices (order_id, station, device_hash, expires_at)
    values (p_order_id, p_station, device_hash_value, claimed_at + interval '30 seconds')
    on conflict (order_id, device_hash) do update
      set station = excluded.station, expires_at = excluded.expires_at;
  perform public.set_order_preparation(p_order_id,p_station,p_device_id,order_row.preparation_mode);
  select * into order_row from public.orders where id=p_order_id;
  -- unavailable_items: righe sospese o eliminate dopo l'invio. Solo informazione per la cassa:
  -- l'ordine resta valido e il totale non cambia.
  return (to_jsonb(order_row) - 'qr_token_hash' - 'claimed_token_hash' - 'client_request_id')
    || jsonb_build_object('claimed_station', p_station, 'claim_expires_at', claimed_at + interval '30 seconds',
      'unavailable_items', coalesce((
        select jsonb_agg(line->>'id') from jsonb_array_elements(order_row.items) line
        where not exists (select 1 from public.menu_items menu
          where menu.id = (line->>'id')::uuid and not menu.suspended)), '[]'::jsonb));
end;
$$;
revoke execute on function public.claim_order_for_station(uuid, text, text) from public;
grant execute on function public.claim_order_for_station(uuid, text, text) to authenticated;

create or replace function public.pay_order_for_station(
  p_order_id uuid, p_station text, p_device_id text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare order_row public.orders%rowtype; device_hash_value text; has_food boolean;
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  device_hash_value := encode(extensions.digest(p_device_id, 'sha256'), 'hex');
  perform public.lock_open_order_event(p_order_id);
  select * into order_row from public.orders where id = p_order_id for update;
  -- Risposta persa dopo un pagamento riuscito: il nuovo tentativo deve dire che è già pagato.
  if found and order_row.status in ('pagato', 'ritiro_parziale', 'consegnato') then raise exception 'already_paid'; end if;
  if not found or order_row.status <> 'in_attesa_pagamento' or not exists (
    select 1 from public.order_claim_devices claims where claims.order_id = p_order_id
      and claims.station = p_station and claims.device_hash = device_hash_value and claims.expires_at > clock_timestamp()
  ) then raise exception 'claim_lost'; end if;
  has_food := order_row.items @> '[{"category":"cibo"}]'::jsonb;
  if has_food then
    perform public.promote_kitchen_waiting(order_row.event_id);
    if order_row.preparation_mode='immediate' and public.kitchen_occupied(order_row.event_id,p_order_id)>=100
      then raise exception 'kitchen_capacity_reached'; end if;
  end if;
  perform public.seed_order_fulfillment(order_row.id, order_row.items);
  update public.orders set kitchen_state=case when not has_food then 'none' when order_row.preparation_mode='deferred' then 'dormant' else 'active' end,
    kitchen_requested_at=case when order_row.preparation_mode='immediate' then clock_timestamp() end,
    kitchen_started_at=case when order_row.preparation_mode='immediate' then clock_timestamp() end,
    status = 'pagato', paid_at = now(), delivered_at = null,
    completed_at = null, claimed_token_hash = null, claim_expires_at = null
    where id = p_order_id returning * into order_row;
  delete from public.order_claim_devices where order_id = p_order_id;
  return to_jsonb(order_row) - 'qr_token_hash' - 'claimed_token_hash' - 'client_request_id';
end;
$$;
revoke execute on function public.pay_order_for_station(uuid, text, text) from public;
grant execute on function public.pay_order_for_station(uuid, text, text) to authenticated;

create or replace function public.create_counter_order(p_alias text, p_notes text, p_items jsonb, p_preparation_mode text default 'immediate')
returns jsonb language plpgsql security definer set search_path = public as $$
declare event_row public.order_events%rowtype; normalized jsonb; calculated_total numeric;
  next_number integer; created_order public.orders%rowtype; stored_mode text; has_food boolean;
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if p_preparation_mode is null or p_preparation_mode not in ('immediate','deferred') then raise exception 'invalid_preparation_mode'; end if;
  if p_alias is null or length(btrim(p_alias)) not between 2 and 32 then raise exception 'invalid_alias'; end if;
  if length(coalesce(p_notes, '')) > 300 then raise exception 'notes_too_long'; end if;
  select * into event_row from public.order_events where is_current for share;
  if not found or event_row.permanently_closed_at is not null then raise exception 'event_closed'; end if;
  normalized := public.normalize_order_items(p_items);
  select sum((line->>'price')::numeric * (line->>'qty')::integer)
    into calculated_total from jsonb_array_elements(normalized) line;
  if calculated_total > 99999.99 then raise exception 'order_total_too_high'; end if;
  -- Senza cibo non c'è nulla da preparare più tardi: come per gli ordini pubblici, vale "subito".
  has_food := normalized @> '[{"category":"cibo"}]'::jsonb;
  stored_mode := case when has_food then p_preparation_mode else 'immediate' end;
  if has_food and stored_mode='immediate' then
    perform lag_private.lock_kitchen_capacity(event_row.id);
    perform public.promote_kitchen_waiting(event_row.id);
    if public.kitchen_occupied(event_row.id)>=100 then raise exception 'kitchen_capacity_reached'; end if;
  end if;
  perform public.apply_order_stock('[]'::jsonb, normalized);
  next_number := lag_private.allocate_order_number(event_row.id);
  insert into public.orders (
    event_id, display_number, alias, notes, items, total, status, paid_at, preparation_mode,
    kitchen_state, kitchen_requested_at, kitchen_started_at
  ) values (
    event_row.id, next_number, btrim(p_alias), nullif(btrim(coalesce(p_notes, '')), ''),
    normalized, calculated_total::numeric(7,2), 'pagato', now(), stored_mode,
    case when not has_food then 'none' when stored_mode='deferred' then 'dormant' else 'active' end,
    case when stored_mode='immediate' then clock_timestamp() end,
    case when stored_mode='immediate' then clock_timestamp() end
  ) returning * into created_order;
  perform public.seed_order_fulfillment(created_order.id, created_order.items);
  return to_jsonb(created_order) - 'qr_token_hash' - 'claimed_token_hash' - 'client_request_id';
end;
$$;

create or replace function public.get_fulfillment_queue(p_station text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare result jsonb;
begin
  if not public.fulfillment_station_allowed(p_station) then raise exception 'not_authorized' using errcode = '42501'; end if;
  select coalesce(jsonb_agg(order_payload order by kitchen_started_at nulls last, kitchen_requested_at nulls last, paid_at, display_number), '[]'::jsonb) into result
  from (
    select orders_row.id, orders_row.display_number, orders_row.alias, orders_row.notes,
      orders_row.paid_at, orders_row.status, orders_row.kitchen_state, orders_row.kitchen_started_at,
      orders_row.kitchen_requested_at, jsonb_agg(jsonb_build_object(
        'id', fulfillment.menu_item_id, 'name', fulfillment.name,
        'subcategory', fulfillment.subcategory, 'station', fulfillment.station,
        'quantity', fulfillment.quantity, 'delivered_quantity', fulfillment.delivered_quantity
      ) order by fulfillment.subcategory, fulfillment.name) as items
    from public.orders orders_row
    join public.order_fulfillment_items fulfillment on fulfillment.order_id = orders_row.id
    where orders_row.status in ('pagato', 'ritiro_parziale')
      and (fulfillment.category<>'cibo' or orders_row.kitchen_state='active')
      and fulfillment.delivered_quantity < fulfillment.quantity
      and (case when p_station = 'cucina' then fulfillment.category = 'cibo' else fulfillment.station = p_station end)
    group by orders_row.id
  ) order_payload;
  return result;
end;
$$;
revoke execute on function public.get_fulfillment_queue(text) from public;
grant execute on function public.get_fulfillment_queue(text) to authenticated;

create or replace function public.get_fulfillment_order_by_qr(p_qr_token text, p_station text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare result jsonb;
begin
  if not public.fulfillment_station_allowed(p_station) then raise exception 'not_authorized' using errcode = '42501'; end if;
  if p_qr_token is null or length(p_qr_token) not between 32 and 80 then raise exception 'invalid_qr_token'; end if;
  select jsonb_build_object(
    'id', orders_row.id, 'display_number', orders_row.display_number,
    'alias', orders_row.alias, 'notes', orders_row.notes, 'paid_at', orders_row.paid_at,
    'status', orders_row.status, 'kitchen_state',orders_row.kitchen_state,
    'items', jsonb_agg(jsonb_build_object(
      'id', fulfillment.menu_item_id, 'name', fulfillment.name,
      'subcategory', fulfillment.subcategory, 'station', fulfillment.station,
      'quantity', fulfillment.quantity, 'delivered_quantity', fulfillment.delivered_quantity
    ) order by fulfillment.name)
  ) into result
  from public.orders orders_row
  join public.order_fulfillment_items fulfillment on fulfillment.order_id = orders_row.id
  where orders_row.qr_token_hash = encode(extensions.digest(p_qr_token, 'sha256'), 'hex')
    and orders_row.status in ('pagato', 'ritiro_parziale')
    and fulfillment.delivered_quantity < fulfillment.quantity
    and (case when p_station = 'cucina' then fulfillment.category = 'cibo' else fulfillment.station = p_station end)
  group by orders_row.id;
  if result is null then raise exception 'order_not_available'; end if;
  return result;
end;
$$;
revoke execute on function public.get_fulfillment_order_by_qr(text, text) from public;
grant execute on function public.get_fulfillment_order_by_qr(text, text) to authenticated;

create or replace function public.deliver_fulfillment_items(
  p_order_id uuid, p_station text, p_items jsonb
)
returns jsonb language plpgsql security definer set search_path = public as $$
declare order_row public.orders%rowtype; normalized jsonb; delivery_id uuid;
  total_quantity integer; total_delivered integer;
begin
  if p_station = 'cucina' or not public.fulfillment_station_allowed(p_station) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'invalid_delivery';
  end if;
  if exists (select 1 from jsonb_array_elements(p_items) item
    where coalesce(item->>'id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      or coalesce(item->>'qty', '') !~ '^[1-9][0-9]{0,3}$') then raise exception 'invalid_delivery'; end if;
  perform public.lock_open_order_event(p_order_id);
  select * into order_row from public.orders where id = p_order_id for update;
  if not found or order_row.status not in ('pagato', 'ritiro_parziale') then raise exception 'order_not_available'; end if;

  if p_station in ('primi','secondi','contorni','dolci','furgone') and order_row.kitchen_state<>'active'
    then raise exception 'kitchen_not_active'; end if;
  with requested as (
    select (item->>'id')::uuid id, sum((item->>'qty')::integer)::integer qty
    from jsonb_array_elements(p_items) item group by 1
  )
  select jsonb_agg(jsonb_build_object('id', requested.id, 'qty', requested.qty)) into normalized
  from requested join public.order_fulfillment_items fulfillment
    on fulfillment.order_id = p_order_id and fulfillment.menu_item_id = requested.id
  where fulfillment.station = p_station and requested.qty <= fulfillment.quantity - fulfillment.delivered_quantity;
  if normalized is null or jsonb_array_length(normalized) <> (
    select count(distinct item->>'id') from jsonb_array_elements(p_items) item
  ) then raise exception 'invalid_delivery_quantity'; end if;

  update public.order_fulfillment_items fulfillment
  set delivered_quantity = fulfillment.delivered_quantity + requested.qty
  from (select (item->>'id')::uuid id, (item->>'qty')::integer qty
    from jsonb_array_elements(normalized) item) requested
  where fulfillment.order_id = p_order_id and fulfillment.menu_item_id = requested.id;

  insert into public.fulfillment_deliveries (order_id, station, quantities, delivered_by)
    values (p_order_id, p_station, normalized, auth.uid()) returning id into delivery_id;
  select sum(quantity), sum(delivered_quantity) into total_quantity, total_delivered
    from public.order_fulfillment_items where order_id = p_order_id;
  update public.orders set
    status = case when total_delivered >= total_quantity then 'consegnato' else 'ritiro_parziale' end,
    delivered_at = case when total_delivered >= total_quantity then now() else null end,
    completed_at = case when total_delivered >= total_quantity then now() else null end
    where id = p_order_id;
  perform public.reconcile_kitchen_order(p_order_id);
  return jsonb_build_object('delivery_id', delivery_id,
    'status', case when total_delivered >= total_quantity then 'consegnato' else 'ritiro_parziale' end);
end;
$$;
revoke execute on function public.deliver_fulfillment_items(uuid, text, jsonb) from public;
grant execute on function public.deliver_fulfillment_items(uuid, text, jsonb) to authenticated;

create or replace function public.undo_fulfillment_delivery(p_delivery_id uuid, p_station text)
returns void language plpgsql security definer set search_path = public as $$
declare delivery_row public.fulfillment_deliveries%rowtype; user_role text;
begin
  select role into user_role from public.profiles where id = auth.uid();
  if not coalesce(user_role in ('admin','cucina','bar'),false) then
    raise exception 'not_authorized' using errcode='42501';
  end if;
  select * into delivery_row from public.fulfillment_deliveries where id=p_delivery_id;
  if not found then raise exception 'delivery_not_available'; end if;
  perform public.lock_open_order_event(delivery_row.order_id);
  perform 1 from public.orders where id=delivery_row.order_id for update;
  select * into delivery_row from public.fulfillment_deliveries where id=p_delivery_id for update;
  if not found or delivery_row.reversed_at is not null then raise exception 'delivery_not_available'; end if;
  if user_role <> 'admin' and (
    not coalesce(public.fulfillment_station_allowed(p_station),false)
    or delivery_row.station is distinct from p_station
    or delivery_row.created_at <= now()-interval '5 minutes'
  ) then raise exception 'undo_window_expired'; end if;
  update public.order_fulfillment_items fulfillment
  set delivered_quantity = greatest(0, fulfillment.delivered_quantity - requested.qty)
  from (select (item->>'id')::uuid id, (item->>'qty')::integer qty
    from jsonb_array_elements(delivery_row.quantities) item) requested
  where fulfillment.order_id = delivery_row.order_id and fulfillment.menu_item_id = requested.id;
  update public.fulfillment_deliveries set reversed_at = now(), reversed_by = auth.uid()
    where id = p_delivery_id;
  update public.orders set status = case when exists (
      select 1 from public.order_fulfillment_items where order_id = delivery_row.order_id and delivered_quantity > 0
    ) then 'ritiro_parziale' else 'pagato' end,
    delivered_at = null, completed_at = null where id = delivery_row.order_id;
  perform public.reconcile_kitchen_order(delivery_row.order_id);
end;
$$;
revoke execute on function public.undo_fulfillment_delivery(uuid, text) from public;
grant execute on function public.undo_fulfillment_delivery(uuid, text) to authenticated;

create or replace function public.get_public_order_statuses(p_qr_tokens text[])
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare result jsonb;
begin
  if p_qr_tokens is null or cardinality(p_qr_tokens) < 1 or cardinality(p_qr_tokens) > 50 then
    raise exception 'invalid_qr_tokens';
  end if;
  if exists (select 1 from unnest(p_qr_tokens) token
    where token is null or length(token) not between 32 and 80) then raise exception 'invalid_qr_tokens'; end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'order_id', orders_row.id, 'status', lag_private.effective_order_status(orders_row.id, orders_row.status, orders_row.created_at),
    'preparation_mode',orders_row.preparation_mode,'kitchen_state',orders_row.kitchen_state,
    'progress', coalesce(progress.payload, '[]'::jsonb)
  )), '[]'::jsonb) into result
  from public.orders orders_row
  left join lateral (
    select jsonb_agg(jsonb_build_object(
      'station', station, 'quantity', quantity, 'delivered', delivered
    ) order by station) payload
    from (select station, sum(quantity)::integer quantity,
      sum(delivered_quantity)::integer delivered
      from public.order_fulfillment_items where order_id = orders_row.id group by station) grouped
  ) progress on true
  where orders_row.qr_token_hash in (
    select encode(extensions.digest(token, 'sha256'), 'hex') from unnest(p_qr_tokens) token
  );
  return result;
end;
$$;
revoke execute on function public.get_public_order_statuses(text[]) from public;
grant execute on function public.get_public_order_statuses(text[]) to anon, authenticated;
revoke execute on function public.submit_public_order(text,text,jsonb,uuid,text,text,uuid,text,text,numeric) from public,anon,authenticated;
grant execute on function public.submit_public_order(text,text,jsonb,uuid,text,text,uuid,text,text,numeric) to service_role;
revoke execute on function public.create_counter_order(text,text,jsonb,text) from public;
grant execute on function public.create_counter_order(text,text,jsonb,text) to authenticated;
create or replace function public.get_fulfillment_order_by_number(p_display_number integer, p_station text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare result jsonb;
begin
  if not public.fulfillment_station_allowed(p_station) then raise exception 'not_authorized' using errcode = '42501'; end if;
  if p_display_number is null or p_display_number<1 then raise exception 'invalid_order_number'; end if;
  select jsonb_build_object(
    'id', orders_row.id, 'display_number', orders_row.display_number,
    'alias', orders_row.alias, 'notes', orders_row.notes, 'paid_at', orders_row.paid_at,
    'status', orders_row.status, 'kitchen_state',orders_row.kitchen_state,
    'items', jsonb_agg(jsonb_build_object(
      'id', fulfillment.menu_item_id, 'name', fulfillment.name,
      'subcategory', fulfillment.subcategory, 'station', fulfillment.station,
      'quantity', fulfillment.quantity, 'delivered_quantity', fulfillment.delivered_quantity
    ) order by fulfillment.name)
  ) into result
  from public.orders orders_row
  join public.order_fulfillment_items fulfillment on fulfillment.order_id = orders_row.id
  where orders_row.display_number=p_display_number and orders_row.event_id=(select id from public.order_events where is_current and permanently_closed_at is null)
    and orders_row.status in ('pagato', 'ritiro_parziale')
    and fulfillment.delivered_quantity < fulfillment.quantity
    and (case when p_station = 'cucina' then fulfillment.category = 'cibo' else fulfillment.station = p_station end)
  group by orders_row.id;
  if result is null then raise exception 'order_not_available'; end if;
  return result;
end;
$$;
revoke execute on function public.get_fulfillment_order_by_number(integer,text) from public;
grant execute on function public.get_fulfillment_order_by_number(integer,text) to authenticated;

-- Situazione incassi consultabile anche a evento aperto (PDF della sezione
-- Gestione evento). Sola lettura e solo aggregati: alias, note e token non
-- escono mai da questa funzione.
-- Statistiche di una serata (p_evening 1-3) o dell'intero evento (null). Interna:
-- la chiama solo get_order_event_snapshot, che ha già controllato il ruolo.
-- Una serata va dalle 06:00 alle 05:59 del giorno dopo (ora di Roma): un ordine
-- pagato all'01:00 di sabato conta per venerdì. La serata 1 è quella dell'apertura
-- ordini; un pagamento fuori dalla durata va nella serata più vicina.
create or replace function public.order_event_snapshot_part(p_event_id uuid, p_evening integer)
returns jsonb
language sql
stable
set search_path = public
as $$
  with event_row as (
    select evening_count, ((opens_at at time zone 'Europe/Rome') - interval '6 hours')::date as first_evening
    from public.order_events where id = p_event_id
  ), paid as (
    -- Dopo la chiusura definitiva report_status conserva lo stato reale dell'ordine.
    select total, items, paid_at from public.orders, event_row
    where event_id = p_event_id
      and coalesce(report_status, status) in ('pagato', 'ritiro_parziale', 'consegnato')
      and (p_evening is null or least(greatest(
        ((paid_at at time zone 'Europe/Rome') - interval '6 hours')::date - event_row.first_evening + 1, 1),
        event_row.evening_count) = p_evening)
  ), sold as (
    select line->>'id' as id, line->>'name' as name, line->>'category' as category,
      line->>'subcategory' as section, sum((line->>'qty')::integer) as quantity,
      sum((line->>'qty')::integer * (line->>'price')::numeric) as revenue
    from paid cross join lateral jsonb_array_elements(paid.items) line
    group by 1, 2, 3, 4
  ), products as (
    -- Anche i prodotti del menu mai venduti: il PDF li indica come "nessun pezzo venduto".
    select coalesce(sold.name, menu.name) as name,
      coalesce(sold.category, menu.category) as category,
      coalesce(sold.section, menu.subcategory) as section,
      coalesce(sold.quantity, 0) as quantity,
      coalesce(sold.revenue, 0) as revenue
    from sold full join public.menu_items menu on menu.id::text = sold.id
  )
  select jsonb_build_object(
    'revenue_total', (select coalesce(sum(total), 0) from paid),
    'orders_paid', (select count(*) from paid),
    -- Ora locale dell'evento: date_trunc sul fuso del server (UTC) sfaserebbe il grafico.
    'hours', (select coalesce(jsonb_agg(jsonb_build_object(
        'hour', hour, 'orders', orders, 'revenue', revenue) order by hour), '[]'::jsonb)
      from (select date_trunc('hour', paid_at at time zone 'Europe/Rome') as hour,
          count(*) as orders, sum(total) as revenue
        from paid where paid_at is not null group by 1) by_hour),
    'products', (select coalesce(jsonb_agg(jsonb_build_object(
        'name', name, 'category', category, 'section', section,
        'quantity', quantity, 'revenue', revenue) order by category, section, quantity desc, name), '[]'::jsonb)
      from products)
  );
$$;

revoke execute on function public.order_event_snapshot_part(uuid, integer) from public, anon, authenticated;

create or replace function public.get_order_event_snapshot()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare event_row public.order_events%rowtype;
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  select * into event_row from public.order_events where is_current limit 1;
  if not found then raise exception 'no_event'; end if;

  -- Con una sola serata le parti coinciderebbero con il totale: "evenings" resta vuoto.
  return jsonb_build_object('event_name', event_row.name, 'generated_at', now())
    || public.order_event_snapshot_part(event_row.id, null)
    || jsonb_build_object('evenings', case when event_row.evening_count = 1 then '[]'::jsonb else (
      select jsonb_agg(public.order_event_snapshot_part(event_row.id, evening) || jsonb_build_object(
          'evening', evening,
          'date', ((event_row.opens_at at time zone 'Europe/Rome') - interval '6 hours')::date + evening - 1)
        order by evening)
      from generate_series(1, event_row.evening_count) evening) end);
end;
$$;

revoke execute on function public.get_order_event_snapshot() from public, anon;
grant execute on function public.get_order_event_snapshot() to authenticated;

-- Salvataggi del torneo: chi gestisce crea, riprende, modifica e risalva più versioni
-- del tabellone. Uno solo è "in onda": salvarlo aggiorna anche il tabellone pubblico.
-- Le vecchie copie di sicurezza diventano salvataggi con la data nel nome.
alter table public.tournament_snapshots add column if not exists name text;
alter table public.tournament_snapshots add column if not exists updated_at timestamptz not null default now();
update public.tournament_snapshots
  set name = 'Copia del ' || to_char(created_at at time zone 'Europe/Rome', 'DD/MM/YYYY HH24:MI'),
    updated_at = created_at
  where name is null;
alter table public.tournament_snapshots alter column name set not null;
alter table public.tournament_snapshots drop constraint if exists tournament_snapshots_reason_allowed;
alter table public.tournament_snapshots add constraint tournament_snapshots_reason_allowed
  check (reason in ('size_change', 'restore', 'manual'));
alter table public.tournament_snapshots drop constraint if exists tournament_snapshots_name_valid;
alter table public.tournament_snapshots add constraint tournament_snapshots_name_valid
  check (length(btrim(name)) between 1 and 60);
create index if not exists tournament_snapshots_updated_at_idx
  on public.tournament_snapshots (updated_at desc);

alter table public.tournament_state add column if not exists live_save_id uuid
  references public.tournament_snapshots(id) on delete set null;

-- Il tabellone già pubblicato diventa il primo salvataggio in onda.
with seeded as (
  insert into public.tournament_snapshots (size, teams, matches, overrides, reason, name, created_by)
  select size, teams, matches, overrides, 'manual', 'Torneo pubblicato', null
  from public.tournament_state
  where id = 'main' and live_save_id is null and jsonb_array_length(teams) = size
  returning id
)
update public.tournament_state set live_save_id = seeded.id from seeded where tournament_state.id = 'main';

-- Da ora si scrive soltanto tramite save_tournament.
drop policy if exists "Gestori archiviano gli snapshot torneo" on public.tournament_snapshots;
revoke insert on public.tournament_snapshots from authenticated;
drop function if exists public.publish_tournament(bigint, integer, jsonb, jsonb, jsonb);

create or replace function public.save_tournament(
  p_id uuid, p_name text, p_expected_updated_at timestamptz,
  p_size integer, p_teams jsonb, p_matches jsonb, p_overrides jsonb, p_publish boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare saved public.tournament_snapshots%rowtype; live_id uuid;
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('admin', 'tournament_manager')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if jsonb_typeof(p_teams) is distinct from 'array' or jsonb_typeof(p_matches) is distinct from 'object'
    or jsonb_typeof(p_overrides) is distinct from 'object' then
    raise exception 'invalid_tournament';
  end if;
  if coalesce(p_size, 0) not in (8, 16, 32, 64) or jsonb_array_length(p_teams) <> p_size
    or length(btrim(coalesce(p_name, ''))) not between 1 and 60
    or exists (select 1 from jsonb_array_elements(p_teams) team where jsonb_typeof(team) <> 'string')
    or exists (select 1 from jsonb_each(p_overrides) entry where jsonb_typeof(entry.value) <> 'string') then
    raise exception 'invalid_tournament';
  end if;
  if exists (select 1 from jsonb_array_elements_text(p_teams) team where length(team) > 20)
    or exists (select 1 from jsonb_each_text(p_overrides) entry where length(entry.value) > 20) then
    raise exception 'team_name_too_long';
  end if;

  -- Il lock sul tabellone pubblico mette in fila i salvataggi: due "in onda" non si incrociano.
  select live_save_id into live_id from public.tournament_state where id = 'main' for update;
  if p_id is null then
    insert into public.tournament_snapshots (size, teams, matches, overrides, reason, name, created_by)
    values (p_size, p_teams, p_matches, p_overrides, 'manual', btrim(p_name), auth.uid())
    returning * into saved;
  else
    -- Se un'altra postazione ha salvato nel frattempo, nessuno sovrascrive il lavoro altrui.
    update public.tournament_snapshots set size = p_size, teams = p_teams, matches = p_matches,
      overrides = p_overrides, name = btrim(p_name), updated_at = now()
    where id = p_id and updated_at = p_expected_updated_at
    returning * into saved;
    if not found then raise exception 'save_conflict'; end if;
  end if;

  if coalesce(p_publish, false) or saved.id = live_id then
    update public.tournament_state set size = p_size, teams = p_teams, matches = p_matches,
      overrides = p_overrides, live_save_id = saved.id, revision = revision + 1, updated_at = now()
    where id = 'main';
    live_id := saved.id;
  end if;
  return to_jsonb(saved) || jsonb_build_object('live', saved.id = live_id);
end;
$$;

revoke execute on function public.save_tournament(uuid, text, timestamptz, integer, jsonb, jsonb, jsonb, boolean)
  from public, anon;
grant execute on function public.save_tournament(uuid, text, timestamptz, integer, jsonb, jsonb, jsonb, boolean)
  to authenticated;

-- Quanto resta da evadere per ogni prodotto: chi sospende o elimina lo vede prima di confermare,
-- e la cucina lo consulta nel pannello Pietanze. Solo conteggi, nessun dato degli ordini.
create or replace function lag_private.menu_item_commitments(p_category text)
returns table (id uuid, paid_portions integer, paid_orders integer, unpaid_portions integer, unpaid_orders integer)
language sql stable set search_path = '' as $$
  select parts.id, sum(parts.paid_portions)::integer, sum(parts.paid_orders)::integer,
    sum(parts.unpaid_portions)::integer, sum(parts.unpaid_orders)::integer
  from (
    select fulfillment.menu_item_id id, sum(fulfillment.quantity - fulfillment.delivered_quantity) paid_portions,
      count(*) paid_orders, 0 unpaid_portions, 0 unpaid_orders
    from public.order_fulfillment_items fulfillment
    join public.orders orders_row on orders_row.id = fulfillment.order_id
    where orders_row.status in ('pagato', 'ritiro_parziale')
      and fulfillment.delivered_quantity < fulfillment.quantity
      and (p_category is null or fulfillment.category = p_category)
    group by fulfillment.menu_item_id
    union all
    select (line->>'id')::uuid, 0, 0, sum((line->>'qty')::integer), count(*)
    from public.orders orders_row
    cross join lateral jsonb_array_elements(orders_row.items) line
    where orders_row.status = 'in_attesa_pagamento'
      and (p_category is null or line->>'category' = p_category)
    group by 1
  ) parts
  group by parts.id;
$$;
revoke execute on function lag_private.menu_item_commitments(text) from public, anon, authenticated;

create or replace function public.get_menu_item_commitments()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('staff', 'cucina', 'bar', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  return (select coalesce(jsonb_agg(to_jsonb(counts)), '[]'::jsonb) from lag_private.menu_item_commitments(null) counts);
end;
$$;
revoke execute on function public.get_menu_item_commitments() from public, anon;
grant execute on function public.get_menu_item_commitments() to authenticated;

-- La cassa usa RPC filtrate per i dati e ascolta solo la revisione della coda.
create table if not exists public.cashier_queue_signal (
  id smallint primary key check (id between 0 and 63),
  revision bigint not null default 0
);
do $$
begin
  if exists (select 1 from pg_attribute where attrelid='public.cashier_queue_signal'::regclass
    and attname='id' and not attisdropped and atttypid='boolean'::regtype) then
    alter table public.cashier_queue_signal drop constraint cashier_queue_signal_id_check, alter column id drop default;
    alter table public.cashier_queue_signal alter column id type smallint using 0::smallint;
    alter table public.cashier_queue_signal add constraint cashier_queue_signal_id_check check (id between 0 and 63);
  end if;
end;
$$;
insert into public.cashier_queue_signal (id)
select bucket from generate_series(0, 63) bucket
on conflict (id) do nothing;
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
  -- Split the revision across rows to avoid serializing unrelated checkout operations.
  update public.cashier_queue_signal set revision = revision + 1
  where id = get_byte(uuid_send(case when tg_op='DELETE' then old.id else new.id end), 15) % 64;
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

-- Receipts and writes commit together. The schema is internal to Postgres.
create table if not exists lag_private.staff_operations (
  actor_id uuid not null references auth.users(id) on delete cascade,
  operation_id uuid not null,
  kind text not null,
  request_hash bytea not null,
  receipt jsonb,
  created_at timestamptz not null default now(),
  primary key (actor_id, operation_id)
);
alter table lag_private.staff_operations drop constraint if exists staff_operations_kind_check;
alter table lag_private.staff_operations add constraint staff_operations_kind_check
  check (kind in ('counter_order', 'delivery', 'menu_save', 'kitchen_hold'));

alter table lag_private.staff_operations enable row level security;
revoke all on lag_private.staff_operations from public, anon, authenticated;

create or replace function lag_private.begin_staff_operation(p_kind text, p_operation_id uuid, p_request jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  actor uuid := auth.uid();
  fingerprint bytea := extensions.digest(p_request::text, 'sha256');
  previous lag_private.staff_operations%rowtype;
begin
  if actor is null or p_operation_id is null or p_request is null then
    raise exception 'invalid_operation';
  end if;

  -- A concurrent retry waits here for the first transaction to commit or roll back.
  insert into lag_private.staff_operations(actor_id, operation_id, kind, request_hash)
  values (actor, p_operation_id, p_kind, fingerprint)
  on conflict (actor_id, operation_id) do nothing;
  if found then return null; end if;

  select * into strict previous from lag_private.staff_operations
  where actor_id = actor and operation_id = p_operation_id;
  if previous.kind <> p_kind or previous.request_hash <> fingerprint then
    raise exception 'operation_id_conflict';
  end if;
  if previous.receipt is null then raise exception 'operation_incomplete'; end if;
  return previous.receipt;
end;
$$;

create or replace function lag_private.finish_staff_operation(p_operation_id uuid, p_receipt jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  update lag_private.staff_operations set receipt = p_receipt
  where actor_id = auth.uid() and operation_id = p_operation_id and receipt is null;
  if not found then raise exception 'operation_incomplete'; end if;
  return p_receipt;
end;
$$;

revoke execute on function lag_private.begin_staff_operation(text, uuid, jsonb) from public, anon, authenticated;
revoke execute on function lag_private.finish_staff_operation(uuid, jsonb) from public, anon, authenticated;
-- The menu wrapper runs as the caller to preserve all menu RLS policies.
grant execute on function lag_private.begin_staff_operation(text, uuid, jsonb) to authenticated;
grant execute on function lag_private.finish_staff_operation(uuid, jsonb) to authenticated;

create or replace function public.change_kitchen_hold_once(
  p_operation_id uuid, p_order_id uuid, p_station text, p_action text
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare receipt jsonb; target public.orders%rowtype;
begin
  if p_action is null or p_action not in ('park', 'resume') then raise exception 'invalid_kitchen_action'; end if;
  if p_station is null or p_station not in ('cucina', 'primi', 'secondi', 'contorni', 'dolci', 'furgone')
    or (p_action = 'park' and p_station <> 'cucina') or not public.fulfillment_station_allowed(p_station)
  then raise exception 'not_authorized' using errcode = '42501'; end if;

  receipt := lag_private.begin_staff_operation('kitchen_hold', p_operation_id,
    jsonb_build_object('order', p_order_id, 'station', p_station, 'action', p_action));
  if receipt is not null then return receipt; end if;

  begin
    perform public.lock_open_order_event(p_order_id);
    select * into target from public.orders where id = p_order_id for update;
    if not found or target.status not in ('pagato', 'ritiro_parziale') or not exists (
      select 1 from public.order_fulfillment_items
      where order_id = p_order_id and category = 'cibo' and delivered_quantity < quantity
        and (p_station = 'cucina' or station = p_station)
    ) then raise exception 'order_not_available'; end if;

    if p_action = 'park' and target.kitchen_state = 'active' then
      update public.orders set kitchen_state = 'parked', kitchen_started_at = null where id = p_order_id;
    elsif p_action = 'resume' and target.kitchen_state = 'parked' then
      update public.orders set kitchen_state = 'waiting', kitchen_requested_at = clock_timestamp(),
        kitchen_started_at = null where id = p_order_id;
    else
      raise exception 'kitchen_state_changed';
    end if;

    perform public.promote_kitchen_waiting(target.event_id);
    select kitchen_state into target.kitchen_state from public.orders where id = p_order_id;
    receipt := jsonb_build_object('ok', true, 'data', jsonb_build_object(
      'order_id', target.id, 'display_number', target.display_number, 'kitchen_state', target.kitchen_state,
      'action', p_action));
  exception when raise_exception then
    receipt := jsonb_build_object('ok', false, 'error', sqlerrm);
  end;
  return lag_private.finish_staff_operation(p_operation_id, receipt);
end;
$$;
revoke execute on function public.change_kitchen_hold_once(uuid, uuid, text, text) from public, anon, authenticated;
grant execute on function public.change_kitchen_hold_once(uuid, uuid, text, text) to authenticated;

create or replace function public.create_counter_order_once(
  p_operation_id uuid, p_expected_event_id uuid, p_alias text, p_notes text,
  p_items jsonb, p_preparation_mode text
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare receipt jsonb; order_data jsonb; current_event uuid;
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('cassa', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  receipt := lag_private.begin_staff_operation('counter_order', p_operation_id, jsonb_build_object(
    'event', p_expected_event_id, 'alias', p_alias, 'notes', p_notes, 'items', p_items, 'mode', p_preparation_mode));
  if receipt is not null then return receipt; end if;

  begin
    select id into current_event from public.order_events
    where is_current and permanently_closed_at is null for share;
    if not found then raise exception 'event_closed'; end if;
    if p_expected_event_id is distinct from current_event then raise exception 'event_changed'; end if;

    order_data := public.create_counter_order(p_alias, p_notes, p_items, p_preparation_mode);
    receipt := jsonb_build_object('ok', true, 'data', jsonb_build_object(
      'display_number', order_data->'display_number', 'preparation_mode', order_data->'preparation_mode'));
  exception
    when raise_exception then receipt := jsonb_build_object('ok', false, 'error', sqlerrm);
    when data_exception or integrity_constraint_violation then
      receipt := jsonb_build_object('ok', false, 'error', 'invalid_counter_order');
  end;
  return lag_private.finish_staff_operation(p_operation_id, receipt);
end;
$$;

create or replace function public.deliver_fulfillment_items_once(
  p_operation_id uuid, p_order_id uuid, p_station text, p_items jsonb
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare receipt jsonb; delivery jsonb; order_number integer;
begin
  if p_station is null or p_station = 'cucina' or not public.fulfillment_station_allowed(p_station) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  receipt := lag_private.begin_staff_operation('delivery', p_operation_id,
    jsonb_build_object('order', p_order_id, 'station', p_station, 'items', p_items));
  if receipt is not null then return receipt; end if;

  begin
    if jsonb_typeof(p_items) is distinct from 'array' then raise exception 'invalid_delivery'; end if;
    if jsonb_array_length(p_items) not between 1 and 100 or exists (
      select 1 from jsonb_array_elements(p_items) item
      where coalesce(item->>'expected_delivered', '') !~ '^(0|[1-9][0-9]{0,8})$'
    ) then raise exception 'invalid_delivery'; end if;

    perform public.lock_open_order_event(p_order_id);
    select display_number into order_number from public.orders where id = p_order_id for update;
    if exists (
      select 1 from jsonb_array_elements(p_items) item
      left join public.order_fulfillment_items current_line on current_line.order_id = p_order_id
        and current_line.station = p_station and current_line.menu_item_id::text = lower(item->>'id')
      where current_line.delivered_quantity is distinct from (item->>'expected_delivered')::integer
    ) then raise exception 'delivery_quantities_changed'; end if;

    delivery := public.deliver_fulfillment_items(p_order_id, p_station, p_items);
    receipt := jsonb_build_object('ok', true, 'data', delivery || jsonb_build_object('display_number', order_number));
  exception
    when raise_exception then receipt := jsonb_build_object('ok', false, 'error', sqlerrm);
    when data_exception or integrity_constraint_violation then
      receipt := jsonb_build_object('ok', false, 'error', 'invalid_delivery');
  end;
  return lag_private.finish_staff_operation(p_operation_id, receipt);
end;
$$;

create or replace function public.save_menu_items_once(
  p_operation_id uuid, p_created jsonb, p_updated jsonb, p_deleted uuid[]
)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare receipt jsonb;
begin
  if not exists (select 1 from public.profiles where id = auth.uid() and role in ('staff', 'cucina', 'bar', 'admin')) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  receipt := lag_private.begin_staff_operation('menu_save', p_operation_id,
    jsonb_build_object('created', p_created, 'updated', p_updated, 'deleted', p_deleted));
  if receipt is not null then return receipt; end if;

  begin
    receipt := jsonb_build_object('ok', true, 'data', public.bulk_upsert_menu_items(p_created, p_updated, p_deleted));
  exception
    when insufficient_privilege then receipt := jsonb_build_object('ok', false, 'error', 'not_authorized');
    when raise_exception or data_exception or integrity_constraint_violation then
      receipt := jsonb_build_object('ok', false, 'error', 'invalid_menu_save');
  end;
  return lag_private.finish_staff_operation(p_operation_id, receipt);
end;
$$;

revoke execute on function public.create_counter_order_once(uuid, uuid, text, text, jsonb, text) from public, anon, authenticated;
revoke execute on function public.deliver_fulfillment_items_once(uuid, uuid, text, jsonb) from public, anon, authenticated;
revoke execute on function public.save_menu_items_once(uuid, jsonb, jsonb, uuid[]) from public, anon, authenticated;
grant execute on function public.create_counter_order_once(uuid, uuid, text, text, jsonb, text) to authenticated;
grant execute on function public.deliver_fulfillment_items_once(uuid, uuid, text, jsonb) to authenticated;
grant execute on function public.save_menu_items_once(uuid, jsonb, jsonb, uuid[]) to authenticated;

-- Separate transactions keep the expiry, privacy and kitchen lock paths independent.
create or replace function lag_private.promote_current_kitchen_queue()
returns void language sql set search_path = '' as $$
  select public.promote_kitchen_waiting(id)
  from public.order_events where is_current and permanently_closed_at is null;
$$;
revoke execute on function lag_private.promote_current_kitchen_queue() from public, anon, authenticated;

create or replace function lag_private.schedule_order_jobs()
returns boolean language plpgsql set search_path = '' as $$
begin
  if to_regprocedure('cron.schedule(text,text,text)') is null then
    return false;
  end if;
  perform cron.schedule('lag-order-expiry', '10 seconds', 'select public.expire_unpaid_orders()');
  perform cron.schedule('lag-order-privacy', '* * * * *', 'select public.purge_completed_order_personal_data()');
  perform cron.schedule('lag-kitchen-queue', '10 seconds', 'select lag_private.promote_current_kitchen_queue()');
  return true;
end;
$$;
revoke execute on function lag_private.schedule_order_jobs() from public, anon, authenticated;

do $$
begin
  if not lag_private.schedule_order_jobs() then
    raise notice 'Order maintenance jobs require pg_cron. Enable it and run select lag_private.schedule_order_jobs() as postgres.';
  end if;
end;
$$;

-- Private station invalidations. The queue and the delivery history remain in the RPCs.
create or replace function public.get_fulfillment_availability(p_area text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare category_key text;
begin
  if p_area is null or p_area not in ('cucina', 'bar') or not public.fulfillment_station_allowed(p_area) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  category_key := case when p_area = 'cucina' then 'cibo' else 'bevande' end;

  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', menu.id, 'name', menu.name, 'subcategory', menu.subcategory,
      'available_portions', menu.available_portions, 'suspended', menu.suspended,
      'paid_portions', coalesce(counts.paid_portions, 0), 'unpaid_portions', coalesce(counts.unpaid_portions, 0)
    ) order by menu.name, menu.id), '[]'::jsonb)
    from public.menu_items menu
    left join lag_private.menu_item_commitments(category_key) counts on counts.id = menu.id
    where menu.category = category_key
  );
end;
$$;
revoke execute on function public.get_fulfillment_availability(text) from public, anon, authenticated;
grant execute on function public.get_fulfillment_availability(text) to authenticated;

create or replace function public.get_fulfillment_station_state(p_station text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'orders', public.get_fulfillment_queue(p_station),
    'recent', case when p_station = 'cucina' then '[]'::jsonb
      else public.get_recent_fulfillment_deliveries(p_station) end
  );
$$;
revoke execute on function public.get_fulfillment_station_state(text) from public, anon, authenticated;
grant execute on function public.get_fulfillment_station_state(text) to authenticated;

create or replace function lag_private.can_receive_fulfillment_broadcast(p_topic text)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(p_topic in (
    'lag:fulfillment:cucina', 'lag:fulfillment:primi', 'lag:fulfillment:secondi',
    'lag:fulfillment:contorni', 'lag:fulfillment:dolci', 'lag:fulfillment:furgone',
    'lag:fulfillment:birre', 'lag:fulfillment:drinks', 'lag:fulfillment:bar'
  ) and public.fulfillment_station_allowed(substr(p_topic, 17)), false);
$$;
revoke execute on function lag_private.can_receive_fulfillment_broadcast(text) from public, anon, authenticated;
grant execute on function lag_private.can_receive_fulfillment_broadcast(text) to anon, authenticated;

create or replace function lag_private.broadcast_fulfillment_stations(p_stations text[])
returns void language plpgsql set search_path = '' as $$
declare station text;
begin
  if coalesce(cardinality(p_stations), 0) = 0
     or to_regprocedure('realtime.send(jsonb,text,text,boolean)') is null then return; end if;

  foreach station in array p_stations loop
    begin
      perform realtime.send('{}'::jsonb, 'queue_changed', 'lag:fulfillment:' || station, true);
    exception when others then
      -- Polling reconciles lost notifications. A Realtime failure must not abort a payment or pickup.
      raise warning 'Fulfillment Realtime unavailable (SQLSTATE %)', sqlstate;
    end;
  end loop;
end;
$$;
revoke execute on function lag_private.broadcast_fulfillment_stations(text[]) from public, anon, authenticated;

create or replace function lag_private.signal_fulfillment_items()
returns trigger language plpgsql security definer set search_path = '' as $$
declare stations text[];
begin
  if tg_op = 'INSERT' then
    -- Counter orders are paid when the lines are inserted. Online food enters the queue
    -- when the subsequent payment changes kitchen_state to active in the same transaction.
    select array_agg(distinct topic order by topic) into stations
    from current_items i join public.orders o on o.id = i.order_id
    cross join lateral (values (i.station), (case when i.category = 'cibo' then 'cucina' end)) t(topic)
    where topic is not null and (i.category = 'bevande' or (o.status = 'pagato' and o.kitchen_state = 'active'));
  else
    select array_agg(distinct topic order by topic) into stations
    from current_items i join previous_items p using (order_id, menu_item_id)
    cross join lateral (values (i.station), (case when i.category = 'cibo' then 'cucina' end)) t(topic)
    where topic is not null and i.delivered_quantity is distinct from p.delivered_quantity;
  end if;
  perform lag_private.broadcast_fulfillment_stations(stations);
  return null;
end;
$$;
revoke execute on function lag_private.signal_fulfillment_items() from public, anon, authenticated;

drop trigger if exists signal_new_fulfillment_items on public.order_fulfillment_items;
create trigger signal_new_fulfillment_items after insert on public.order_fulfillment_items
  referencing new table as current_items for each statement execute function lag_private.signal_fulfillment_items();

drop trigger if exists signal_changed_fulfillment_items on public.order_fulfillment_items;
create trigger signal_changed_fulfillment_items after update on public.order_fulfillment_items
  referencing new table as current_items old table as previous_items
  for each statement execute function lag_private.signal_fulfillment_items();

create or replace function lag_private.signal_fulfillment_kitchen()
returns trigger language plpgsql security definer set search_path = '' as $$
declare stations text[];
begin
  select array_agg(distinct station order by station) into stations
  from public.order_fulfillment_items
  where order_id = new.id and category = 'cibo' and delivered_quantity < quantity;
  if stations is not null then
    perform lag_private.broadcast_fulfillment_stations(array_prepend('cucina', stations));
  end if;
  return null;
end;
$$;
revoke execute on function lag_private.signal_fulfillment_kitchen() from public, anon, authenticated;

drop trigger if exists signal_fulfillment_kitchen on public.orders;
create trigger signal_fulfillment_kitchen after update of kitchen_state on public.orders
  for each row when (old.kitchen_state is distinct from new.kitchen_state
    and new.kitchen_state in ('active', 'parked') and new.status in ('pagato', 'ritiro_parziale'))
  execute function lag_private.signal_fulfillment_kitchen();

create or replace function lag_private.signal_fulfillment_event_close()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform lag_private.broadcast_fulfillment_stations(
    array['bar', 'birre', 'contorni', 'cucina', 'dolci', 'drinks', 'furgone', 'primi', 'secondi']);
  return null;
end;
$$;
revoke execute on function lag_private.signal_fulfillment_event_close() from public, anon, authenticated;

drop trigger if exists signal_fulfillment_event_close on public.order_events;
create trigger signal_fulfillment_event_close after update of permanently_closed_at on public.order_events
  for each row when (old.permanently_closed_at is null and new.permanently_closed_at is not null)
  execute function lag_private.signal_fulfillment_event_close();

-- Supabase manages the realtime schema. Standalone database installations still support polling.
do $$
begin
  if to_regclass('realtime.messages') is null
     or to_regprocedure('realtime.topic()') is null
     or to_regprocedure('realtime.send(jsonb,text,text,boolean)') is null then return; end if;

  drop policy if exists "LAG staff receive fulfillment broadcast" on realtime.messages;
  create policy "LAG staff receive fulfillment broadcast" on realtime.messages
    for select to authenticated
    using (extension = 'broadcast'
      and (select lag_private.can_receive_fulfillment_broadcast(realtime.topic())));

  -- These restrictions keep other applications' permissive policies from opening LAG topics.
  drop policy if exists "LAG fulfillment broadcast read restriction" on realtime.messages;
  create policy "LAG fulfillment broadcast read restriction" on realtime.messages
    as restrictive for select to public
    using (
      (coalesce(topic, '') not like 'lag:fulfillment:%'
        and coalesce((select realtime.topic()), '') not like 'lag:fulfillment:%')
      or (extension = 'broadcast' and (select lag_private.can_receive_fulfillment_broadcast(realtime.topic()))
        and lag_private.can_receive_fulfillment_broadcast(topic))
    );

  drop policy if exists "LAG fulfillment broadcast write restriction" on realtime.messages;
  create policy "LAG fulfillment broadcast write restriction" on realtime.messages
    as restrictive for insert to public
    with check (coalesce(topic, '') not like 'lag:fulfillment:%'
      and coalesce((select realtime.topic()), '') not like 'lag:fulfillment:%');
end;
$$;

-- The operational UI uses scoped invalidations; row payloads do not need to be published.
do $$
begin
  if exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime'
    and schemaname = 'public' and tablename = 'order_fulfillment_items') then
    alter publication supabase_realtime drop table public.order_fulfillment_items;
  end if;
end;
$$;

commit;
