// Isolated PostgreSQL verification. Never connects to the live Supabase project.
// Role decisions of 2026-10-03: the bar manages drinks only, the kitchen keeps the
// whole menu, only cashiers and admins close the event, staff no longer reads pushes.
import assert from "node:assert/strict";
import { migratedDatabase } from "./pglite-harness.mjs";

const { db, asUser, rpc, userWithRole } = await migratedDatabase();
const [bar, kitchen, staff, cashier] = [
  await userWithRole("bar"),
  await userWithRole("cucina"),
  await userWithRole("staff"),
  await userWithRole("cassa"),
];
const insert = (category, subcategory, name) =>
  db.query(
    "insert into menu_items(category,subcategory,name,price,available_portions) values ($1,$2,$3,4,10) returning id",
    [category, subcategory, name],
  );
const beer = (await insert("bevande", "birre", "Birra test")).rows[0].id;
const sandwich = (await insert("cibo", "secondi", "Panino test")).rows[0].id;
const portions = async (id) =>
  (await db.query("select available_portions from menu_items where id=$1", [id])).rows[0]?.available_portions;
const update = (id, set) => db.query(`update menu_items set ${set} where id=$1`, [id]);

await asUser(bar, async () => {
  await update(beer, "available_portions=3, price=5");
  await update(sandwich, "available_portions=0");
  await assert.rejects(update(beer, "category='cibo', subcategory='secondi'"), /row-level security/);
  await assert.rejects(insert("cibo", "dolci", "Torta test"), /row-level security/);
  await insert("bevande", "drinks", "Spritz test");
  await db.query("delete from menu_items where id=$1", [sandwich]);
});
assert.equal(await portions(beer), 3, "the bar updates drink stock");
assert.equal(await portions(sandwich), 10, "the bar cannot touch or delete food");
console.log("PASS: the bar manages drinks only.");

await asUser(kitchen, () => update(beer, "price=6, available_portions=8"));
assert.equal(await portions(beer), 8);
console.log("PASS: the kitchen still manages the whole menu, prices included.");

await db.exec("insert into push_broadcasts(kind,title,message) values ('tournament','Titolo','Messaggio')");
assert.equal((await asUser(staff, () => db.query("select id from push_broadcasts"))).rows.length, 0);
console.log("PASS: staff no longer reads the push history.");

const revision = async () =>
  (await db.query("select sum(revision) as revision from cashier_queue_signal having count(*) > 0")).rows[0]?.revision;
await db.exec(
  "update order_events set manual_closed=false, opens_at=now()-interval '1 hour', closes_at=now()+interval '1 hour'",
);
const revisionBefore = Number(await asUser(cashier, revision));
assert.equal(await asUser(staff, revision), undefined);
assert.equal(await asUser(kitchen, revision), undefined);
assert.equal(await asUser(bar, revision), undefined);
await assert.rejects(asUser(null, revision), /permission denied/);
const pending = await rpc("submit_public_order", [
  "Ordine test",
  "Nota operativa",
  JSON.stringify([{ id: sandwich, qty: 1 }]),
  crypto.randomUUID(),
  crypto.randomUUID(),
]);
assert.equal(Number(await asUser(cashier, revision)), revisionBefore + 1);
assert.deepEqual((await asUser(cashier, () => db.query("select id from orders"))).rows, []);
const queue = await asUser(cashier, () => rpc("get_cashier_pending_orders"));
assert.equal(queue[0].id, pending.order_id);
assert.equal(queue[0].notes, undefined);
assert.equal(queue[0].qr_token_hash, undefined);
const device = crypto.randomUUID();
const pay = (name) => asUser(cashier, () => rpc(name, [pending.order_id, "cassa_1", device]));
await pay("claim_order_for_station");
assert.equal(Number(await asUser(cashier, revision)), revisionBefore + 1);
await pay("pay_order_for_station");
assert.equal(Number(await asUser(cashier, revision)), revisionBefore + 2);
assert.deepEqual(await asUser(cashier, () => rpc("get_cashier_pending_orders")), []);
console.log("PASS: the cashier sees a queue signal and the filtered queue, with no access to full order rows.");

await assert.rejects(
  asUser(staff, () => rpc("close_order_event")),
  /not_authorized/,
);
await asUser(cashier, () => rpc("close_order_event"));
console.log("PASS: only cashiers and admins close the event.");
await db.close();
