-- Private station invalidations. The queue and the delivery history remain in the RPCs.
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
