import assert from "node:assert/strict";
import { setTimeout as delay } from "node:timers/promises";
import { createDb, invariantSql, jsonb, lit } from "../stress/lib.mjs";

const db = createDb();
const cashier = crypto.randomUUID();
const kitchen = crypto.randomUUID();
const device = lit(crypto.randomUUID());
const asCashier = { as: "authenticated", user: cashier };
const asKitchen = { as: "authenticated", user: kitchen };
const gateway = { as: "service_role" };
const kitchenStation = lit("secondi");
const cashStation = lit("cassa_1");

async function ok(call) {
  const result = await call;
  assert.equal(result.error, null, result.error?.message);
  return result.data;
}

async function until(description, check) {
  const deadline = Date.now() + 18000;
  while (Date.now() < deadline) {
    if (await check()) return;
    await delay(125);
  }
  assert.fail(description);
}

const owner = (query) => db.admin_sql(query);
const rpc = (name, args, role) => ok(db.rpc(name, args, role));
const items = (id) => jsonb([{ id, qty: 1 }]);
const state = (order) => owner("select kitchen_state from public.orders where id=" + lit(order.order_id));
const hold = (operation, order, action, station) =>
  rpc("change_kitchen_hold_once", [lit(operation), lit(order.order_id), station, lit(action)], asKitchen);
const claim = (order) => rpc("claim_order_for_station", [lit(order.order_id), cashStation, device], asCashier);
const pay = (order) => rpc("pay_order_for_station", [lit(order.order_id), cashStation, device], asCashier);
const available = (item) => owner("select available_portions from public.menu_items where id=" + lit(item));
const publicOrder = (orderItems, preparation = "immediate") =>
  rpc(
    "submit_public_order",
    [
      lit("Cliente"),
      lit("Nota riservata"),
      orderItems,
      lit(crypto.randomUUID()),
      lit(crypto.randomUUID()),
      "''",
      "null",
      "null",
      lit(preparation),
    ],
    gateway,
  );

try {
  db.start({ maxConnections: 24, preloadCron: true });
  await owner("create extension pg_cron with schema pg_catalog");
  await db.installSchema();
  assert.equal(await owner("select lag_private.schedule_order_jobs()"), "t");
  assert.deepEqual(await owner(`select json_object_agg(jobname,schedule) from cron.job where active`), {
    "lag-order-expiry": "10 seconds",
    "lag-order-privacy": "* * * * *",
    "lag-kitchen-queue": "10 seconds",
  });
  await owner("select cron.alter_job(jobid,active:=false) from cron.job where jobname like 'lag-%'");
  await owner(`insert into auth.users values (${lit(cashier)}),(${lit(kitchen)});
    update public.profiles set role = case when id = ${lit(cashier)} then 'admin' else 'cucina' end
    where id in (${lit(cashier)}, ${lit(kitchen)});
    update public.order_events set manual_closed=false, opens_at=now()-interval '1 hour',
      closes_at=now()+interval '1 hour', max_pending_orders=200 where is_current`);
  const product = (name, category, section) =>
    owner(`insert into public.menu_items(category,subcategory,name,price,stock_capacity,available_portions)
      values (${lit(category)},${lit(section)},${lit(name)},5,1000,1000) returning id`);
  const food = await product("Panino", "cibo", "secondi");
  const beer = await product("Birra", "bevande", "birre");
  const held = await publicOrder(items(food));
  await claim(held);
  await pay(held);
  await ok(
    db.sql(
      `select public.create_counter_order('Banco',null,${items(food)},'immediate')
    from generate_series(1,98)`,
      asCashier,
    ),
  );
  const lease = await publicOrder(items(food));
  await claim(lease);
  const first = await publicOrder(items(food), "deferred");
  const second = await publicOrder(items(food), "deferred");
  for (const order of [first, second]) {
    await claim(order);
    await pay(order);
    assert.equal(
      (await rpc("activate_kitchen_order", [lit(order.order_id), kitchenStation], asKitchen)).kitchen_state,
      "waiting",
    );
  }
  const event = await owner("select id from public.order_events where is_current");
  const occupied = () => rpc("kitchen_occupied", [lit(event)]);
  assert.equal(await occupied(), 100);
  const beforeHold = await available(food);
  const parkId = crypto.randomUUID();
  const parks = await Promise.all([
    hold(parkId, held, "park", lit("cucina")),
    hold(parkId, held, "park", lit("cucina")),
  ]);
  assert.deepEqual(parks[0], parks[1]);
  assert.equal(parks[0].data.kitchen_state, "parked");
  assert.equal(await state(first), "active");
  assert.equal(await state(second), "waiting");
  assert.equal((await hold(crypto.randomUUID(), held, "resume", kitchenStation)).data.kitchen_state, "waiting");
  assert.equal(await occupied(), 100);
  await owner(`update public.order_claim_devices set expires_at=now()-interval '1 second'
    where order_id=${lit(lease.order_id)}`);
  await owner(
    "select cron.alter_job(jobid,schedule:='1 seconds',active:=true) from cron.job where jobname='lag-kitchen-queue'",
  );
  await until("pg_cron did not promote the oldest order", async () => (await state(second)) === "active");
  assert.equal(await state(held), "waiting");
  assert.equal(await occupied(), 100);
  await rpc("deliver_fulfillment_items", [lit(first.order_id), kitchenStation, items(food)], asKitchen);
  assert.equal(await state(held), "active");
  assert.equal(await occupied(), 100);
  assert.equal(await available(food), beforeHold);
  console.log(
    "PASS: parallel retries release a single slot; the native kitchen job promotes FIFO and a resumed paid order joins the tail.",
  );

  const finished = await publicOrder(items(beer));
  await claim(finished);
  await pay(finished);
  await rpc("deliver_fulfillment_items", [lit(finished.order_id), lit("birre"), items(beer)], asCashier);
  const skip = await publicOrder(items(beer));
  await ok(
    db.sql(
      `select public.submit_public_order('Cliente','Nota riservata',${items(beer)},gen_random_uuid(),
    gen_random_uuid()::text) from generate_series(1,51)`,
      gateway,
    ),
  );
  await owner(`update public.orders set created_at=now()-interval '61 minutes' where status='in_attesa_pagamento'
    and id<>${lit(lease.order_id)}; update public.orders set delivered_at=now()-interval '6 minutes'
    where id=${lit(finished.order_id)}`);
  const beforeExpiry = await available(beer);
  const recent = await ok(
    db.sql("begin read only; select public.get_recent_fulfillment_deliveries('birre'); commit", asCashier),
  );
  assert.equal(recent.find((entry) => entry.order_id === finished.order_id).alias, null);
  assert.equal(await owner("select notes from public.orders where id=" + lit(finished.order_id)), "Nota riservata");
  const locked = db.sql(`set application_name='hold_expiring_reservation'; begin;
    select 1 from public.orders where id=${lit(skip.order_id)} for update; select pg_sleep(4); commit`);
  await until(
    "test reservation lock was not acquired",
    async () =>
      (await owner(`select exists(select 1 from pg_stat_activity where application_name='hold_expiring_reservation'
      and wait_event='PgSleep')`)) === "t",
  );

  assert.equal(await rpc("expire_unpaid_orders", []), 50);
  assert.equal(await available(beer), beforeExpiry + 50);
  assert.equal(await rpc("expire_unpaid_orders", []), 1);
  assert.equal(await available(beer), beforeExpiry + 51);
  assert.equal(await owner("select status from public.orders where id=" + lit(skip.order_id)), "in_attesa_pagamento");
  await ok(locked);
  await owner(`select cron.alter_job(jobid,schedule:='1 seconds',active:=true) from cron.job
    where jobname in ('lag-order-expiry','lag-order-privacy')`);
  await until(
    "pg_cron did not complete stock and privacy jobs",
    async () =>
      (await available(beer)) === beforeExpiry + 52 &&
      (await owner("select alias is null and notes is null from public.orders where id=" + lit(finished.order_id))) ===
        "t",
  );
  assert.equal(await rpc("expire_unpaid_orders", []), 0);
  assert.equal(await available(beer), beforeExpiry + 52);
  assert.equal(
    await owner(
      "select count(*) from public.orders where status='annullato' and (alias is not null or notes is not null)",
    ),
    0,
  );
  assert.deepEqual(await owner(invariantSql), []);
  console.log(
    "PASS: expiry skips a locked reservation, returns at most 50 reservations per batch and restores stock once; native cron completes expiry and privacy.",
  );
} finally {
  db.stop();
}
