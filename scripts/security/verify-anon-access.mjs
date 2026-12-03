// Isolated PostgreSQL verification. Never connects to the live Supabase project.
// Decision of 2026-12-03: without login (anon) only the public page's functions are callable,
// no table is writable, and objects created later are not granted to anon automatically.
import assert from "node:assert/strict";
import { migratedDatabase } from "./pglite-harness.mjs";

const PUBLIC_FUNCTIONS = [
  "get_ordering_catalog()",
  "get_ordering_status()",
  "get_public_order_statuses(p_qr_tokens text[])",
  "has_push_subscription(p_endpoint text, p_auth text)",
  "recover_order_history(p_token text, p_before uuid)",
];

const { db, asUser, rpc } = await migratedDatabase();
const callable = async () =>
  (
    await db.query(`select p.proname||'('||pg_get_function_identity_arguments(p.oid)||')' as f from pg_proc p
      where p.pronamespace='public'::regnamespace and has_function_privilege('anon', p.oid, 'EXECUTE') order by 1`)
  ).rows.map((row) => row.f);

assert.deepEqual(await callable(), PUBLIC_FUNCTIONS);
const writable = await db.query(`select c.relname||' '||p.name as item from pg_class c
  cross join (values ('INSERT'),('UPDATE'),('DELETE'),('TRUNCATE')) p(name)
  where c.relnamespace='public'::regnamespace and c.relkind='r' and has_table_privilege('anon', c.oid, p.name)`);
assert.deepEqual(writable.rows, []);
console.log("PASS: anon reaches only the public page's functions and writes no table.");

// Staff functions answer "permission denied" before running; the public page still works.
await asUser(null, async () => {
  await assert.rejects(rpc("close_order_event"), /permission denied/);
  await assert.rejects(rpc("bulk_upsert_menu_items", ["[]", "[]", "{}"]), /permission denied/);
  assert.equal(typeof (await rpc("get_ordering_status")), "object");
});
console.log("PASS: anon is refused by staff functions and still reads the ordering status.");

// A function or table added later, even one forgetting its grants, stays closed to anon
// while logged-in staff keep the Supabase default.
await db.exec(`create function public.future_staff_action() returns int language sql as 'select 1';
  create table public.future_table(id int);`);
for (const [role, allowed] of [
  ["anon", false],
  ["authenticated", true],
]) {
  const row = (
    await db.query(
      `select has_function_privilege($1,'public.future_staff_action()','EXECUTE') f,
        has_table_privilege($1,'public.future_table','INSERT') t`,
      [role],
    )
  ).rows[0];
  assert.deepEqual([row.f, row.t], [allowed, allowed], `${role} on future objects`);
}
console.log("PASS: objects created later are not granted to anon.");
