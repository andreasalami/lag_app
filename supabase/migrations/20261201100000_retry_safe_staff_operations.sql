-- Receipts and writes commit together. The schema is internal to Postgres.
create schema if not exists lag_private;
revoke all on schema lag_private from public, anon, authenticated;
grant usage on schema lag_private to authenticated;

create table if not exists lag_private.staff_operations (
  actor_id uuid not null references auth.users(id) on delete cascade,
  operation_id uuid not null,
  kind text not null check (kind in ('counter_order', 'delivery', 'menu_save')),
  request_hash bytea not null,
  receipt jsonb,
  created_at timestamptz not null default now(),
  primary key (actor_id, operation_id)
);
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
    where is_current and permanently_closed_at is null for update;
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
