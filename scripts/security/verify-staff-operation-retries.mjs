// Real, independent PostgreSQL connections. The harness uses an isolated Unix socket.
import assert from "node:assert/strict";
import { setTimeout as delay } from "node:timers/promises";
import { createDb, invariantSql, jsonb, lit } from "../stress/lib.mjs";

const embedded = process.argv.includes("--embedded");
const db = embedded ? await createEmbeddedDb() : createDb();

async function createEmbeddedDb() {
  const { migratedDatabase } = await import("./pglite-harness.mjs");
  const { db: connection, asUser } = await migratedDatabase();
  let queue = Promise.resolve();
  function sql(query, { as = "postgres", user = null } = {}) {
    const next = queue.then(async () => {
      const execute = async () => {
        const results = await connection.exec(query);
        const row = results.at(-1)?.rows[0];
        return row ? Object.values(row)[0] : null;
      };
      try {
        return { data: await (as === "postgres" ? execute() : asUser(user, execute)), error: null };
      } catch (error) {
        return { data: null, error };
      }
    });
    // Role changes and operations must be sequential on PGlite's single connection.
    queue = next.then(() => {});
    return next;
  }
  return {
    sql,
    async admin_sql(query) {
      const { data, error } = await sql(query);
      if (error) throw error;
      return data;
    },
    rpc(name, args, options) {
      return sql(`select public.${name}(${args.join(", ")})`, options);
    },
    stop: () => connection.close(),
  };
}
const uuid = () => crypto.randomUUID();
const actor = (user) => ({ as: "authenticated", user });
const repeat = (call, count = 12) => Promise.all(Array.from({ length: count }, call));

async function receipt(result) {
  const { data, error } = await result;
  assert.equal(error, null, error?.message);
  return data;
}

function identical(results, expected) {
  for (const result of results) {
    assert.equal(result.error, null, result.error?.message);
    assert.deepEqual(result.data, expected);
  }
}

async function makeActor(role) {
  const id = uuid();
  await db.admin_sql(
    `insert into auth.users values (${lit(id)}); update public.profiles set role=${lit(role)} where id=${lit(id)}`,
  );
  return id;
}

async function menuItem(name, category, subcategory, price, stock) {
  return db.admin_sql(`insert into public.menu_items(category, subcategory, name, price, available_portions, stock_capacity)
    values (${lit(category)}, ${lit(subcategory)}, ${lit(name)}, ${price}, ${stock}, ${stock}) returning id`);
}

const stock = (id) => db.admin_sql(`select available_portions from public.menu_items where id=${lit(id)}`);
const delivered = (orderId, itemId) =>
  db.admin_sql(
    `select delivered_quantity from public.order_fulfillment_items where order_id=${lit(orderId)} and menu_item_id=${lit(itemId)}`,
  );

try {
  if (!embedded) {
    db.start({ maxConnections: 40 });
    await db.installSchema();
  }
  await db.admin_sql(
    "update public.order_events set manual_closed=false, opens_at=now()-interval '1 hour', closes_at=now()+interval '1 hour'",
  );
  const event = await db.admin_sql("select id from public.order_events where is_current");
  const [cashier, bar, secondBar, kitchen] = await Promise.all([
    makeActor("cassa"),
    makeActor("bar"),
    makeActor("bar"),
    makeActor("cucina"),
  ]);
  const beer = await menuItem("Birra prova", "bevande", "birre", 4, 50);
  const sandwich = await menuItem("Panino prova", "cibo", "secondi", 5, 20);

  const manual = (id, args = {}) => [
    lit(id),
    lit(args.event ?? event),
    lit(args.alias ?? "Ritiro prova"),
    lit("Nota sintetica"),
    jsonb(args.items ?? [{ id: beer, qty: 6 }]),
    lit("immediate"),
  ];
  const counter = (id, args) => db.rpc("create_counter_order_once", manual(id, args), actor(cashier));
  const pickup = (user, id, order, qty, expected) =>
    db.rpc(
      "deliver_fulfillment_items_once",
      [lit(id), lit(order), lit("birre"), jsonb([{ id: beer, qty, expected_delivered: expected }])],
      actor(user),
    );
  const save = (user, id, updated, created = []) =>
    db.rpc("save_menu_items_once", [lit(id), jsonb(created), jsonb(updated), "'{}'::uuid[]"], actor(user));

  const counterId = uuid();
  const firstWave = await repeat(() => counter(counterId));
  const orderReceipt = await receipt(firstWave[0]);
  assert.deepEqual(orderReceipt, { ok: true, data: { display_number: 1, preparation_mode: "immediate" } });
  identical(firstWave, orderReceipt);
  assert.deepEqual(await receipt(counter(counterId)), orderReceipt);
  const order = await db.admin_sql("select id from public.orders where display_number=1");
  assert.equal(await db.admin_sql("select count(*) from public.orders"), 1);
  assert.equal(Number(await db.admin_sql("select sum(total) from public.orders where status='pagato'")), 24);
  assert.equal(await stock(beer), 44);
  assert.equal((await counter(counterId, { alias: "Dati diversi" })).error?.message, "operation_id_conflict");
  assert.equal((await db.rpc("create_counter_order_once", manual(counterId), actor(bar))).error?.code, "42501");
  console.log(
    `PASS: 12 ${embedded ? "sequential" : "concurrent"} counter requests and later retries create one paid order with one stock movement and its original receipt.`,
  );

  const wrongEvent = uuid();
  const rejectedId = uuid();
  const rejected = await receipt(counter(rejectedId, { event: wrongEvent }));
  assert.deepEqual(rejected, { ok: false, error: "event_changed" });
  assert.deepEqual(await receipt(counter(rejectedId, { event: wrongEvent })), rejected);
  assert.equal(await db.admin_sql("select count(*) from public.orders"), 1);

  const deliveryId = uuid();
  const deliveryWave = await repeat(() => pickup(bar, deliveryId, order, 2, 0));
  const partial = await receipt(deliveryWave[0]);
  assert.equal(partial.ok, true);
  assert.equal(partial.data.status, "ritiro_parziale");
  identical(deliveryWave, partial);
  assert.equal(await delivered(order, beer), 2);

  const contenders = await Promise.all([pickup(bar, uuid(), order, 1, 2), pickup(secondBar, uuid(), order, 1, 2)]);
  const results = await Promise.all(contenders.map(receipt));
  assert.equal(results.filter((result) => result.ok).length, 1);
  assert.deepEqual(
    results.find((result) => !result.ok),
    { ok: false, error: "delivery_quantities_changed" },
  );
  assert.equal(await delivered(order, beer), 3);
  const lastId = uuid();
  const last = await receipt(pickup(bar, lastId, order, 3, 3));
  assert.equal(last.data.status, "consegnato");
  assert.deepEqual(await receipt(pickup(bar, lastId, order, 3, 3)), last);
  assert.deepEqual(await receipt(pickup(bar, deliveryId, order, 2, 0)), partial);
  await receipt(db.rpc("undo_fulfillment_delivery", [lit(last.data.delivery_id), lit("birre")], actor(bar)));
  assert.deepEqual(await receipt(pickup(bar, lastId, order, 3, 3)), last);
  assert.equal(await delivered(order, beer), 3);
  assert.equal(await db.admin_sql("select count(*) from public.fulfillment_deliveries"), 3);
  console.log(
    "PASS: duplicate partial and final receipts preserve quantities, stale picks from a second device are rejected, and a replay does not reverse undo.",
  );

  const saveId = uuid();
  const edit = [{ id: beer, original_available_portions: 44, available_portions: 49 }];
  const menuWave = await repeat(() => save(bar, saveId, edit));
  const saved = await receipt(menuWave[0]);
  assert.deepEqual(saved, { ok: true, data: { missing: [] } });
  identical(menuWave, saved);
  assert.equal(await stock(beer), 49);
  const sale = await receipt(counter(uuid(), { items: [{ id: beer, qty: 3 }] }));
  assert.equal(sale.ok, true);
  assert.equal(await stock(beer), 46);
  assert.deepEqual(await receipt(save(bar, saveId, edit)), saved);
  assert.equal(await stock(beer), 46);
  assert.equal(
    (await save(bar, saveId, [{ ...edit[0], available_portions: 50 }])).error?.message,
    "operation_id_conflict",
  );

  const newItem = { id: uuid(), category: "bevande", subcategory: "birre", name: "Nuova birra", price: 4 };
  const deniedId = uuid();
  const forbidden = await receipt(save(bar, deniedId, [{ id: sandwich, price: 3 }], [newItem]));
  assert.deepEqual(forbidden, { ok: false, error: "not_authorized" });
  assert.deepEqual(await receipt(save(bar, deniedId, [{ id: sandwich, price: 3 }], [newItem])), forbidden);
  assert.equal(await db.admin_sql(`select count(*) from public.menu_items where id=${lit(newItem.id)}`), 0);
  assert.equal((await save(cashier, uuid(), edit)).error?.code, "42501");
  assert.equal((await db.sql("select * from lag_private.staff_operations", actor(kitchen))).error?.code, "42501");
  assert.equal((await db.rpc("create_counter_order_once", manual(uuid()), { as: "anon" })).error?.code, "42501");
  console.log(
    "PASS: repeated stock changes apply once even across sales, RLS still filters the menu, and a denied batch leaves no partial writes.",
  );

  const rolledBackId = uuid();
  const rollbackRequest = manual(rolledBackId, { items: [{ id: beer, qty: 1 }] });
  const rollback = `begin;
    select public.create_counter_order_once(${rollbackRequest.join(", ")});
    ${embedded ? "" : "select pg_sleep(0.5) /* lag_staff_retry_held */;"}
    rollback;`;
  const held = db.sql(rollback, actor(cashier));
  if (embedded) {
    assert.equal((await held).error, null);
  } else {
    let heldReached = false;
    for (let attempt = 0; attempt < 30 && !heldReached; attempt++) {
      heldReached =
        (await db.admin_sql(`select exists(select 1 from pg_stat_activity
        where wait_event='PgSleep' and query like '%lag_staff_retry_held%')`)) === "t";
      if (!heldReached) await delay(10);
    }
    assert.equal(heldReached, true, "the first transaction must hold its uncommitted operation");
  }
  const afterRollback = await repeat(() => db.rpc("create_counter_order_once", rollbackRequest, actor(cashier)), 8);
  assert.equal((await held).error, null);
  const finished = await receipt(afterRollback[0]);
  assert.deepEqual(finished, { ok: true, data: { display_number: 3, preparation_mode: "immediate" } });
  identical(afterRollback, finished);
  assert.equal(await db.admin_sql("select count(*) from public.orders"), 3);
  assert.equal(await stock(beer), 45);
  assert.deepEqual(await db.admin_sql(invariantSql), []);
  console.log("PASS: retries take over after a rollback, with stock, order numbers and fulfillment ledger reconciled.");

  await receipt(db.rpc("close_order_event", [], actor(cashier)));
  assert.deepEqual(await receipt(counter(counterId)), orderReceipt);
  assert.deepEqual(await receipt(pickup(bar, deliveryId, order, 2, 0)), partial);
  assert.deepEqual(await receipt(counter(uuid())), { ok: false, error: "event_closed" });
  const privateData = await db.admin_sql(
    `select receipt from lag_private.staff_operations where operation_id=${lit(counterId)}`,
  );
  assert.deepEqual(Object.keys(privateData.data).sort(), ["display_number", "preparation_mode"]);
  assert.equal(await db.admin_sql("select count(*) from lag_private.staff_operations where receipt is null"), 0);
  console.log(
    "PASS: historical receipts remain recoverable after event closure and contain only the fields needed by the UI.",
  );
} finally {
  await db.stop();
}
