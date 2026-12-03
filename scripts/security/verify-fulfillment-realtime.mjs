import assert from "node:assert/strict";
import { emptyDatabase, installFiles, migrationFiles } from "./pglite-harness.mjs";

const db = await emptyDatabase();
try {
  // Supabase supplies these objects. The test keeps the inserts and RLS in PostgreSQL.
  await db.exec(`
    create schema realtime;
    create table realtime.messages (
      topic text not null, event text not null, payload jsonb, private boolean, extension text not null
    );
    create function realtime.topic() returns text language sql stable
      as $$ select nullif(current_setting('realtime.topic', true), '') $$;
    create function realtime.send(payload jsonb, event text, topic text, private boolean)
      returns void language sql as $$
      insert into realtime.messages (payload, event, topic, private, extension)
      values ($1, $2, $3, $4, 'broadcast');
    $$;
    alter table realtime.messages enable row level security;
    grant usage on schema realtime to anon, authenticated;
    grant select, insert on realtime.messages to anon, authenticated;
    create policy broad_read on realtime.messages for select using (true);
    create policy broad_write on realtime.messages for insert with check (true);
  `);
  await installFiles(db, migrationFiles());

  async function actor(role) {
    const id = crypto.randomUUID();
    await db.query("insert into auth.users values ($1)", [id]);
    await db.query("update public.profiles set role=$2 where id=$1", [id, role]);
    return id;
  }
  const kitchen = await actor("cucina");
  const bar = await actor("bar");
  const admin = await actor("admin");
  const cashier = await actor("cassa");
  await db.exec(
    "update public.order_events set manual_closed=false, opens_at=now()-interval '1 hour', closes_at=now()+interval '1 hour' where is_current",
  );
  const product = async (name, category, section) =>
    (
      await db.query(
        "insert into public.menu_items(name, category, subcategory, price, stock_capacity, available_portions) values ($1,$2,$3,5,100,100) returning id",
        [name, category, section],
      )
    ).rows[0].id;
  const beer = await product("Birra prova", "bevande", "birre");
  const food = await product("Panino prova", "cibo", "secondi");
  const read = async (action, user, topic = "", role = user ? "authenticated" : "anon") => {
    await db.exec("set role " + role);
    try {
      await db.query("select set_config('request.jwt.claim.sub',$1,false), set_config('realtime.topic',$2,false)", [
        user ?? "",
        topic,
      ]);
      return await action();
    } finally {
      await db.exec("reset role");
    }
  };
  const rpc = async (name, args = []) =>
    (await db.query("select public." + name + "(" + args.map((_, i) => "$" + (i + 1)).join(",") + ") as result", args))
      .rows[0].result;
  const calls = (...properties) => db.query("select * from realtime.messages order by topic", properties);
  const topics = async (...expected) => {
    const { rows } = await calls();
    assert.deepEqual(
      rows.map(({ topic }) => topic.replace("lag:fulfillment:", "")),
      expected,
    );
    for (const row of rows) {
      assert.equal(row.event, "queue_changed");
      assert.equal(row.private, true);
      assert.deepEqual(row.payload, {});
    }
    await db.exec("truncate realtime.messages");
  };
  const submit = (mode) =>
    read(
      () =>
        rpc("submit_public_order", [
          "Cliente",
          "Nota riservata",
          JSON.stringify([
            { id: food, qty: 2 },
            { id: beer, qty: 2 },
          ]),
          crypto.randomUUID(),
          crypto.randomUUID(),
          "",
          null,
          null,
          mode,
        ]),
      null,
      "",
      "service_role",
    );
  const device = crypto.randomUUID();
  const pay = async (order) => {
    await read(() => rpc("claim_order_for_station", [order.order_id, "cassa_1", device]), cashier);
    await read(() => rpc("pay_order_for_station", [order.order_id, "cassa_1", device]), cashier);
  };
  const order = await submit("immediate");
  await topics();
  const foodCounts = await read(() => rpc("get_fulfillment_availability", ["cucina"]), kitchen);
  assert.deepEqual(
    foodCounts.map(({ id, unpaid_portions }) => [id, unpaid_portions]),
    [[food, 2]],
  );
  await assert.rejects(
    read(() => rpc("get_fulfillment_availability", ["bar"]), kitchen),
    /not_authorized/,
  );
  await pay(order);
  const publicMessage = (user, topic) =>
    read(
      () => db.query("select count(*)::integer count from realtime.messages where topic=$1", [topic]),
      user,
      topic,
    ).then(({ rows }) => rows[0].count);
  assert.equal(await publicMessage(kitchen, "lag:fulfillment:secondi"), 1);
  assert.equal(await publicMessage(bar, "lag:fulfillment:secondi"), 0);
  assert.equal(await publicMessage(bar, "lag:fulfillment:birre"), 1);
  assert.equal(await publicMessage(cashier, "lag:fulfillment:cucina"), 0);
  assert.equal(await publicMessage(null, "lag:fulfillment:cucina"), 0);
  await assert.rejects(
    read(
      () =>
        db.exec("insert into realtime.messages values ('lag:fulfillment:birre','queue_changed','{}',true,'broadcast')"),
      bar,
      "lag:fulfillment:birre",
    ),
    /row-level security/,
  );
  await topics("birre", "cucina", "secondi");

  const dormant = await submit("deferred");
  await pay(dormant);
  await topics("birre");
  await db.exec("begin");
  await read(() => rpc("activate_kitchen_order", [dormant.order_id, "secondi"]), kitchen);
  assert.equal((await calls()).rows.length, 2);
  await db.exec("rollback");
  await topics();

  const quantities = JSON.stringify([{ id: food, qty: 1 }]);
  const delivered = await read(
    () => rpc("deliver_fulfillment_items", [order.order_id, "secondi", quantities]),
    kitchen,
  );
  await topics("cucina", "secondi");
  await db.exec("begin read only");
  const snapshot = await read(() => rpc("get_fulfillment_station_state", ["secondi"]), kitchen);
  await db.exec("commit");
  assert.equal(snapshot.recent[0].id, delivered.delivery_id);
  assert.equal(snapshot.orders[0].items[0].delivered_quantity, 1);
  await assert.rejects(
    read(() => rpc("get_fulfillment_station_state", ["secondi"]), bar),
    /not_authorized/,
  );
  await read(() => rpc("undo_fulfillment_delivery", [delivered.delivery_id, "secondi"]), kitchen);
  await topics("cucina", "secondi");

  await read(() => rpc("change_kitchen_hold_once", [crypto.randomUUID(), order.order_id, "cucina", "park"]), kitchen);
  await topics("cucina", "secondi");
  await read(() => rpc("change_kitchen_hold_once", [crypto.randomUUID(), order.order_id, "cucina", "resume"]), kitchen);
  await topics("cucina", "secondi");
  await read(() => rpc("close_order_event"), admin);
  await topics("bar", "birre", "contorni", "cucina", "dolci", "drinks", "furgone", "primi", "secondi");
  assert.equal(
    await db
      .query(
        "select 1 from pg_publication_tables where pubname='supabase_realtime' and tablename='order_fulfillment_items'",
      )
      .then(({ rows }) => rows.length),
    0,
  );
  console.log(
    "PASS: private station invalidations contain no order data; authorization, rollback, payments, partial pickups, undo, holds and event closure reconcile.",
  );
} finally {
  await db.close();
}
