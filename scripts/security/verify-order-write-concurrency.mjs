import assert from "node:assert/strict";
import { setTimeout as delay } from "node:timers/promises";
import { createDb, invariantSql, jsonb, lit } from "../stress/lib.mjs";

if (process.argv.includes("--embedded")) {
  await verifyNumberingUpgrade();
} else {
  await verifyConcurrentWrites();
}

async function verifyNumberingUpgrade() {
  const { emptyDatabase, installFiles, migrationFiles, schemaFile } = await import("./pglite-harness.mjs");
  const connection = await emptyDatabase();
  try {
    const migrations = migrationFiles();
    const isConcurrencyMigration = (file) => file.pathname.includes("20261201113000_concurrent_order_writes");
    const previous = migrations.slice(0, migrations.findIndex(isConcurrencyMigration));
    const upgrade = migrations.filter(isConcurrencyMigration);
    assert.equal(upgrade.length, 1);
    await installFiles(connection, previous);
    const event = (await connection.query("select id from public.order_events where is_current")).rows[0].id;
    const cashier = crypto.randomUUID();
    await connection.query("insert into auth.users values ($1)", [cashier]);
    await connection.query("update public.profiles set role='cassa' where id=$1", [cashier]);
    const beer = (
      await connection.query(`insert into public.menu_items(category,subcategory,name,price)
      values ('bevande','birre','Birra',4) returning id`)
    ).rows[0].id;
    const createOrder = async () => {
      const result = await connection.query(`select public.create_counter_order('Banco',null,$1,'immediate') as data`, [
        JSON.stringify([{ id: beer, qty: 1 }]),
      ]);
      return result.rows[0].data.display_number;
    };
    await connection.query("select set_config('request.jwt.claim.sub',$1,false)", [cashier]);
    assert.deepEqual([await createOrder(), await createOrder()], [1, 2]);
    await connection.query("update public.orders set display_number=41 where event_id=$1 and display_number=2", [
      event,
    ]);
    await connection.exec("update public.cashier_queue_signal set revision=17 where id");
    await installFiles(connection, upgrade);
    assert.equal(await createOrder(), 42);
    assert.equal(
      (await connection.query("select revision from public.cashier_queue_signal where id=0")).rows[0].revision,
      17,
    );
    await installFiles(connection, [schemaFile]);
    assert.equal(await createOrder(), 43);
    assert.deepEqual(
      (
        await connection.query("select display_number from public.orders where event_id=$1 order by 1", [event])
      ).rows.map(({ display_number }) => display_number),
      [1, 41, 42, 43],
    );
    console.log("PASS: upgrade preserves legacy numbers and queue revision; reinstall does not reset allocation.");
  } finally {
    await connection.close();
  }
}

async function verifyConcurrentWrites() {
  const db = createDb();
  const uuid = () => crypto.randomUUID();
  const cashier = uuid();
  const station = lit("cassa_1");
  const asCashier = { as: "authenticated", user: cashier };
  const asGateway = { as: "service_role" };
  const ok = async (call) => {
    const result = await call;
    assert.equal(result.error, null, result.error?.message);
    return result.data;
  };
  const rejected = async (call, message) => {
    const result = await call;
    assert.match(result.error?.message ?? "", message);
  };
  const rpc = (name, args, actor, label, timeout = "8s") =>
    db.sql(
      `set application_name=${lit(label ?? "order_concurrency_test")}; set statement_timeout=${lit(timeout)};
      select public.${name}(${args.join(", ")});`,
      actor,
    );
  const items = (item, qty = 1) => jsonb([{ id: item, qty }]);
  const publicOrder = ({ event, item, qty, request = uuid(), qr = uuid(), recovery, label, timeout }) =>
    rpc(
      "submit_public_order",
      [lit("Cliente prova"), "null", items(item, qty), lit(request), lit(qr), lit(""), lit(event), lit(recovery)],
      asGateway,
      label,
      timeout,
    );
  const counter = (event, item, label, timeout) =>
    rpc(
      "create_counter_order_once",
      [lit(uuid()), lit(event), lit("Banco prova"), "null", items(item), lit("immediate")],
      asCashier,
      label,
      timeout,
    );
  const product = (name, category = "bevande", section = "birre", stock = 100) =>
    db.admin_sql(`insert into public.menu_items(category,subcategory,name,price,available_portions,stock_capacity)
      values (${lit(category)},${lit(section)},${lit(name)},4,${lit(stock)},${lit(stock)}) returning id`);
  const stockOf = (item) => db.admin_sql(`select available_portions from public.menu_items where id=${lit(item)}`);

  async function waitForActivity(label, condition) {
    for (let attempt = 0; attempt < 50; attempt += 1) {
      const found = await db.admin_sql(`select exists(select 1 from pg_stat_activity
        where application_name=${lit(label)} and ${condition})`);
      if (found === "t") return;
      await delay(15);
    }
    assert.fail(`${label} did not reach ${condition}`);
  }
  const hold = (label, query, actor) =>
    db.sql(`set application_name=${lit(label)}; begin; ${query}; select pg_sleep(1.75); commit;`, actor);
  const sleeping = (label) => waitForActivity(label, "wait_event='PgSleep'");
  const waitingForLock = (label) => waitForActivity(label, "wait_event_type='Lock'");
  const assertSleeping = async (label) => {
    assert.equal(
      await db.admin_sql(
        `select exists(select 1 from pg_stat_activity where application_name=${lit(label)} and wait_event='PgSleep')`,
      ),
      "t",
      "the independent write must finish while the unrelated transaction is still held",
    );
  };

  const close = (label) => rpc("close_order_event", [], asCashier, label);
  const openNext = async (limit) => {
    const next = await ok(
      rpc(
        "create_next_order_event",
        [lit("Prossimo evento"), "now()-interval '1 hour'", "now()+interval '1 hour'", String(limit)],
        asCashier,
      ),
    );
    assert.equal(next.manual_closed, true);
    await ok(rpc("set_ordering_paused", ["false"], asCashier));
    return next;
  };

  try {
    db.start({ maxConnections: 48 });
    await db.installSchema();
    await db.admin_sql(`insert into auth.users values (${lit(cashier)});
      update public.profiles set role='cassa' where id=${lit(cashier)};
      update public.order_events set manual_closed=false, opens_at=now()-interval '1 hour',
        closes_at=now()+interval '1 hour', max_pending_orders=100 where is_current`);
    const event = await db.admin_sql("select id from public.order_events where is_current");
    const [beer, wine, scarce] = await Promise.all([
      product("Birra"),
      product("Vino", "bevande", "vini"),
      product("Ultime porzioni", "bevande", "birre", 2),
    ]);

    const blockedStock = hold("hold_beer_stock", `select 1 from public.menu_items where id=${lit(beer)} for update`);
    await sleeping("hold_beer_stock");
    const first = publicOrder({ event, item: beer, label: "submit_waiting_on_beer" });
    await waitingForLock("submit_waiting_on_beer");
    const independent = await ok(publicOrder({ event, item: wine, timeout: "900ms" }));
    assert.equal(independent.display_number, 1);
    await assertSleeping("hold_beer_stock");
    const firstOrder = await ok(first);
    await ok(blockedStock);
    assert.equal(firstOrder.display_number, 2);
    console.log("PASS: held stock for one product does not block a public order for a different product.");

    const mixed = await Promise.all(
      Array.from({ length: 24 }, (_, i) =>
        i % 2 === 0 ? ok(publicOrder({ event, item: beer })) : ok(counter(event, wine)),
      ),
    );
    const numbers = mixed.map((result) => result.data?.display_number ?? result.display_number);
    assert.deepEqual(
      numbers.sort((a, b) => a - b),
      Array.from({ length: 24 }, (_, i) => i + 3),
    );
    assert.equal(await stockOf(beer), 87);
    assert.equal(await stockOf(wine), 87);
    console.log("PASS: 24 concurrent public and counter orders share one gap-free sequence and account for stock.");

    const orderA = firstOrder.order_id;
    const orderB = await db.admin_sql(`select id from public.orders where event_id=${lit(event)}
      and status='in_attesa_pagamento' and get_byte(uuid_send(id),15)%64 <> get_byte(uuid_send(${lit(orderA)}::uuid),15)%64
      order by display_number limit 1`);
    assert.ok(orderB);
    const [deviceA, deviceB] = [uuid(), uuid()].map(lit);
    await ok(rpc("claim_order_for_station", [lit(orderA), station, deviceA], asCashier));
    const payArgs = [lit(orderA), station, deviceA].join(", ");
    const payingA = hold("hold_first_payment", `select public.pay_order_for_station(${payArgs})`, asCashier);
    await sleeping("hold_first_payment");
    await ok(rpc("claim_order_for_station", [lit(orderB), station, deviceB], asCashier, "claim_second_order", "900ms"));
    await ok(rpc("pay_order_for_station", [lit(orderB), station, deviceB], asCashier, "pay_second_order", "900ms"));
    await assertSleeping("hold_first_payment");
    await ok(payingA);
    console.log("PASS: a claim and payment on a different signal row complete before an unrelated payment commits.");

    const limited = await Promise.all([
      publicOrder({ event, item: scarce, qty: 2 }),
      publicOrder({ event, item: scarce, qty: 2 }),
    ]);
    assert.equal(limited.filter(({ error }) => !error).length, 1);
    assert.match(limited.find(({ error }) => error).error.message, /^stock_unavailable:/);
    assert.equal(await stockOf(scarce), 0);
    assert.deepEqual(await db.admin_sql(invariantSql), []);
    console.log("PASS: simultaneous reservations of the same stock cannot oversell.");

    const beforeReplay = await stockOf(beer);
    const replay = { event, item: beer, request: uuid(), qr: uuid() };
    const repeated = await Promise.all(Array.from({ length: 12 }, () => ok(publicOrder(replay))));
    assert.deepEqual(repeated, Array(12).fill(repeated[0]));
    assert.equal(await stockOf(beer), beforeReplay - 1);
    console.log("PASS: concurrent public retries return the same order and reserve stock once.");

    const inFlight = hold(
      "hold_order_before_close",
      `select public.create_counter_order('Banco prima di chiusura', null, ${items(wine)}, 'immediate')`,
      asCashier,
    );
    await sleeping("hold_order_before_close");
    const closing = close("close_waiting_for_order");
    await waitingForLock("close_waiting_for_order");
    await ok(inFlight);
    const report = await ok(closing);
    assert.equal(report.summary.orders_total, 29);
    assert.equal(report.summary.orders_paid, 15);
    assert.equal(report.summary.revenue_total, 60);
    await rejected(publicOrder({ event, item: wine }), /^event_closed$/);
    console.log(
      "PASS: event closure waits for an in-flight write, includes it in the report and rejects a later write.",
    );

    const next = await openNext(10);
    for (let n = 1; n <= 9; n += 1) {
      assert.equal((await ok(publicOrder({ event: next.id, item: beer }))).display_number, n);
    }
    const beforeCap = [await stockOf(beer), await stockOf(wine)];
    const holdingNumber = hold(
      "hold_number_for_capacity",
      `select 1 from lag_private.order_event_numbers where event_id=${lit(next.id)} for update`,
    );
    await sleeping("hold_number_for_capacity");
    const atCapacity = [
      publicOrder({ event: next.id, item: beer, label: "capacity_contender_beer" }),
      publicOrder({ event: next.id, item: wine, label: "capacity_contender_wine" }),
    ];
    await waitingForLock("capacity_contender_beer");
    await waitingForLock("capacity_contender_wine");
    const admitted = await Promise.all(atCapacity);
    await ok(holdingNumber);
    assert.equal(admitted.filter(({ error }) => !error).length, 1);
    assert.equal(admitted.find(({ data }) => data).data.display_number, 10);
    assert.match(admitted.find(({ error }) => error).error.message, /^capacity_reached$/);
    assert.equal((await stockOf(beer)) + (await stockOf(wine)), beforeCap[0] + beforeCap[1] - 1);
    assert.equal((await ok(counter(next.id, wine))).data.display_number, 11);
    await ok(close());
    console.log(
      "PASS: the pending cap is rechecked at allocation and rejected admission leaves no stock movement or number gap.",
    );

    const third = await openNext(100);
    const recovery = Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString("base64url");
    const recovered = async (item, label) => {
      const request = uuid();
      const qr = await db.admin_sql(`select public.recovery_order_qr(${lit(recovery)},${lit(request)})`);
      return publicOrder({ event: third.id, item, request, qr, recovery, label });
    };
    for (let n = 1; n <= 2; n += 1) await ok(recovered(beer));
    const rateGate = hold(
      "hold_number_for_rate",
      `select 1 from lag_private.order_event_numbers where event_id=${lit(third.id)} for update`,
    );
    await sleeping("hold_number_for_rate");
    const rateResults = [recovered(beer, "rate_contender_beer"), recovered(wine, "rate_contender_wine")];
    await waitingForLock("rate_contender_beer");
    await waitingForLock("rate_contender_wine");
    const rate = await Promise.all(rateResults);
    await ok(rateGate);
    assert.equal(rate.filter(({ error }) => !error).length, 1);
    assert.match(rate.find(({ error }) => error).error.message, /^public_order_rate_limit$/);
    assert.equal((await ok(counter(third.id, wine))).data.display_number, 4);

    const [foodA, foodB] = await Promise.all([
      product("Panino", "cibo", "secondi", null),
      product("Pasta", "cibo", "primi", null),
    ]);
    await ok(
      db.sql(
        `do $$ begin
      for slot in 1..99 loop
        perform public.create_counter_order('Banco prova',null,${items(foodA)},'immediate');
      end loop;
    end $$;`,
        asCashier,
      ),
    );
    const finalSlot = await Promise.all([ok(counter(third.id, foodA)), ok(counter(third.id, foodB))]);
    assert.equal(finalSlot.filter(({ ok }) => ok).length, 1);
    assert.equal(finalSlot.find(({ ok }) => !ok).error, "kitchen_capacity_reached");
    assert.equal(await db.admin_sql(`select public.kitchen_occupied(${lit(third.id)})`), 100);
    assert.deepEqual(await db.admin_sql(invariantSql), []);
    console.log(
      "PASS: concurrent recovery requests respect their rate limit, and just one order gets the final kitchen slot.",
    );
  } finally {
    db.stop();
  }
}
