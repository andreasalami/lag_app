// Isolated PostgreSQL verification. Never connects to the live Supabase project.
// LAG_AUDIT_PGLITE_MODULE may point to a temporary local PGlite installation.
//
// schema.sql is applied by hand in the Supabase SQL Editor, while CI installs the
// database from supabase/migrations/. Nothing forced the two to agree, so a fix
// landing in only one of them stayed invisible until an event day. This installs
// both into separate throwaway databases and compares the resulting catalog:
// tables, columns, constraints, indexes, policies, grants, RLS, realtime and every
// function body. Any divergence fails the build with the exact offending object.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { emptyDatabase, installFiles, migrationFiles, schemaFile } from "./pglite-harness.mjs";

async function install(files) {
  const db = await emptyDatabase();
  await installFiles(db, files);
  return db;
}

// Comments and line wrapping inside a function body are not behaviour: comparing
// raw source would report a reformatting as a schema drift and train us to ignore
// this check. Strip line comments and collapse whitespace before comparing.
const normalize = (body) =>
  body
    .replace(/--[^\n]*/g, " ")
    .replace(/\s+/g, " ")
    .trim();

const PROBES = {
  functions: `select n.nspname||'.'||p.proname||'('||pg_get_function_identity_arguments(p.oid)||') secdef='
      ||p.prosecdef::text||' volatility='||p.provolatile::text||' >> '||coalesce(p.prosrc,'') as item
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname in ('public', 'lag_private')`,
  columns: `select table_schema||'.'||table_name||'.'||column_name||' '||data_type||' nullable='||is_nullable
      ||' default='||coalesce(column_default,'-') as item
    from information_schema.columns where table_schema in ('public', 'lag_private')`,
  constraints: `select conrelid::regclass::text||' | '||conname||' | '||pg_get_constraintdef(oid) as item
    from pg_constraint where connamespace in ('public'::regnamespace, 'lag_private'::regnamespace)`,
  indexes: `select indexname||' | '||indexdef as item from pg_indexes where schemaname in ('public', 'lag_private')`,
  policies: `select tablename||' | '||policyname||' | '||cmd||' | using '||coalesce(qual,'-')
      ||' | check '||coalesce(with_check,'-') as item
    from pg_policies where schemaname in ('public', 'lag_private')`,
  rowLevelSecurity: `select n.nspname||'.'||c.relname||' rls='||c.relrowsecurity::text as item
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('public', 'lag_private') and c.relkind = 'r'`,
  functionGrants: `select n.nspname||'.'||p.proname||'('||pg_get_function_identity_arguments(p.oid)||') '||grantee.role
      ||' execute='||has_function_privilege(grantee.role, p.oid, 'EXECUTE')::text as item
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    cross join (values ('anon'),('authenticated')) grantee(role)
    where n.nspname in ('public', 'lag_private')`,
  tableGrants: `select n.nspname||'.'||c.relname||' '||grantee.role||' '||privilege.name||'='
      ||has_table_privilege(grantee.role, c.oid, privilege.name)::text as item
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    cross join (values ('anon'),('authenticated')) grantee(role)
    cross join (values ('SELECT'),('INSERT'),('UPDATE'),('DELETE')) privilege(name)
    where n.nspname in ('public', 'lag_private') and c.relkind = 'r'`,
  schemaGrants: `select n.nspname||' '||grantee.role||' usage='||has_schema_privilege(grantee.role, n.oid, 'USAGE')::text as item
    from pg_namespace n cross join (values ('anon'),('authenticated')) grantee(role)
    where n.nspname in ('public', 'lag_private')`,
  realtime: `select c.relname as item
    from pg_publication_rel r join pg_class c on c.oid = r.prrelid`,
};

async function snapshot(db) {
  const result = {};
  for (const [name, query] of Object.entries(PROBES)) {
    result[name] = (await db.query(query)).rows.map((row) => normalize(row.item)).sort();
  }
  return result;
}

// Static guards, checked before spending time on two database installs.
// schema.sql used to be a plain concatenation of the migrations, so the same
// function was defined up to three times and only the last one was live. Keeping
// it to one definition per function is what makes the file readable at all.
const schemaText = readFileSync(schemaFile, "utf8");
const defined = [...schemaText.matchAll(/^create or replace function (?:public|lag_private)\.([a-z_]+)\s*\(/gm)].map(
  (m) => m[1],
);
const repeated = [...new Set(defined.filter((name, i) => defined.indexOf(name) !== i))];
assert.deepEqual(repeated, [], `schema.sql defines the same function more than once: ${repeated.join(", ")}`);

// Every statement must be able to roll back together: a half-applied schema is
// harder to diagnose than a failed one.
assert.deepEqual(
  [schemaText.match(/^begin;$/gm)?.length ?? 0, schemaText.match(/^commit;$/gm)?.length ?? 0],
  [1, 1],
  "schema.sql must run as exactly one transaction: one begin; and one commit;",
);

const migrations = migrationFiles();

const fromMigrations = await install(migrations);
const expected = await snapshot(fromMigrations);
await fromMigrations.close();

function differences(actual) {
  const failures = [];
  for (const name of Object.keys(PROBES)) {
    const inSchema = new Set(actual[name]);
    const inMigrations = new Set(expected[name]);
    for (const item of expected[name])
      if (!inSchema.has(item)) failures.push(`${name}: missing from schema.sql -> ${item.slice(0, 200)}`);
    for (const item of actual[name])
      if (!inMigrations.has(item)) failures.push(`${name}: only in schema.sql -> ${item.slice(0, 200)}`);
  }
  return failures;
}

const fromSchema = await install([schemaFile]);
assert.deepEqual(
  differences(await snapshot(fromSchema)),
  [],
  "schema.sql and the migration chain describe different databases",
);
await fromSchema.close();
console.log(
  `PASS: schema.sql matches the migration chain (${Object.values(expected).flat().length} catalog entries compared).`,
);

// schema.sql is also how an existing database gets upgraded (README). Starting from
// every past version of the chain, applying it must land on the same final database:
// an upgrade once left an old submit_public_order callable by anon, bypassing Turnstile.
for (let applied = 1; applied < migrations.length; applied += 1) {
  const upgraded = await install([...migrations.slice(0, applied), schemaFile]);
  const failures = differences(await snapshot(upgraded));
  await upgraded.close();
  const from = migrations[applied - 1].pathname.split("/").pop();
  assert.deepEqual(failures, [], `schema.sql does not upgrade a database at ${from} to the final state`);
}
console.log(`PASS: schema.sql upgrades every past version (${migrations.length - 1}) to the final state.`);
