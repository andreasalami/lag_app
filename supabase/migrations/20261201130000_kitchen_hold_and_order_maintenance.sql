-- Paid kitchen holds and bounded PostgreSQL jobs for expiry, privacy and queue progress.

alter table public.orders drop constraint if exists orders_kitchen_state_check;
alter table public.orders add constraint orders_kitchen_state_check
  check (kitchen_state in ('none', 'reserved', 'dormant', 'waiting', 'active', 'parked', 'done'));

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

create index if not exists order_claim_devices_expiry_idx
  on public.order_claim_devices (expires_at);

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

alter table lag_private.staff_operations drop constraint if exists staff_operations_kind_check;
alter table lag_private.staff_operations add constraint staff_operations_kind_check
  check (kind in ('counter_order', 'delivery', 'menu_save', 'kitchen_hold'));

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
