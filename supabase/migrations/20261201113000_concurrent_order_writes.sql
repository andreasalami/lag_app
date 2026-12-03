begin;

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

create or replace function lag_private.check_public_order_admission(
  p_event_id uuid, p_pending_limit integer, p_recovery_hash text
)
returns void language plpgsql set search_path = '' as $$
begin
  if (select count(*) from public.orders where event_id=p_event_id and status='in_attesa_pagamento') >= p_pending_limit
    then raise exception 'capacity_reached'; end if;
  if p_recovery_hash is not null and (select count(*) from public.orders
    where recovery_token_hash=p_recovery_hash and created_at > now()-interval '1 minute') >= 3
    then raise exception 'public_order_rate_limit'; end if;
end;
$$;
revoke execute on function lag_private.check_public_order_admission(uuid, integer, text) from public, anon, authenticated;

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
   where order_id=p_order_id and station=p_station and device_hash=encode(extensions.digest(p_device_id,'sha256'),'hex') and expires_at>now())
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

  perform public.expire_unpaid_orders();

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
    return jsonb_build_object(
      'event_id', event_row.id, 'event_name', event_row.name,
      'order_id', existing_order.id, 'display_number', existing_order.display_number,
      'status', existing_order.status, 'alias', existing_order.alias, 'notes', existing_order.notes,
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
declare order_row public.orders%rowtype; device_hash_value text; active_station text;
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
  delete from public.order_claim_devices where order_id=p_order_id and expires_at <= now();
  if order_row.created_at <= now()-interval '60 minutes' and not exists (
    select 1 from public.order_claim_devices c where c.order_id=p_order_id and c.expires_at>now()
  ) then raise exception 'reservation_expired'; end if;
  select claims.station into active_station from public.order_claim_devices claims
    where claims.order_id = p_order_id and claims.expires_at > now() limit 1;
  if active_station is not null and active_station <> p_station then raise exception 'order_already_claimed'; end if;
  insert into public.order_claim_devices (order_id, station, device_hash, expires_at)
    values (p_order_id, p_station, device_hash_value, now() + interval '30 seconds')
    on conflict (order_id, device_hash) do update
      set station = excluded.station, expires_at = excluded.expires_at;
  perform public.set_order_preparation(p_order_id,p_station,p_device_id,order_row.preparation_mode);
  select * into order_row from public.orders where id=p_order_id;
  -- unavailable_items: righe sospese o eliminate dopo l'invio. Solo informazione per la cassa:
  -- l'ordine resta valido e il totale non cambia.
  return (to_jsonb(order_row) - 'qr_token_hash' - 'claimed_token_hash' - 'client_request_id')
    || jsonb_build_object('claimed_station', p_station, 'claim_expires_at', now() + interval '30 seconds',
      'unavailable_items', coalesce((
        select jsonb_agg(line->>'id') from jsonb_array_elements(order_row.items) line
        where not exists (select 1 from public.menu_items menu
          where menu.id = (line->>'id')::uuid and not menu.suspended)), '[]'::jsonb));
end;
$$;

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
      and claims.station = p_station and claims.device_hash = device_hash_value and claims.expires_at > now()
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

commit;
