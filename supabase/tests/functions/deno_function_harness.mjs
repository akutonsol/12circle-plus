// Runs a Deno edge function's REAL index.ts under Node, so its behaviour -- not only its source
// text -- can be tested (Phase 5, independent review R2: K-23, J23, J29, J30, R2-7, R2-8, R2-9).
//
// index.ts imports esm.sh modules and calls Deno.serve, so Node cannot import it. This helper
// strips the TypeScript types (node:module stripTypeScriptTypes, Node >= 22.13), removes the
// import statements, and runs the module body as a function whose parameters are the imported
// names: remote imports (https://...) get the fakes a test passes, relative imports (./x.mjs) the
// real sibling modules. Deno.env.get reads the `env` the test passes; Deno.serve hands back the
// request handler. No network, no Stripe account, no credential: every value is a fake.
//
// Not a test file itself (no .test.mjs suffix); the *.test.mjs files that use it skip with a
// reason on a Node without type stripping.
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import nodeModule from 'node:module';

export const FN = resolve(dirname(fileURLToPath(import.meta.url)), '../../functions');
export const CAN_STRIP = typeof nodeModule.stripTypeScriptTypes === 'function';
export const SKIP = CAN_STRIP ? false : 'needs Node >= 22.13 (node:module stripTypeScriptTypes) to run index.ts';

const IMPORT = /^import\s+([\s\S]+?)\s+from\s+'([^']+)';[ \t]*$/gm;

/** Load supabase/functions/<name>/index.ts; returns the handler it passes to Deno.serve. */
export async function loadFunction(name, { remote = {}, env = {}, console: con = null } = {}) {
  const src = readFileSync(resolve(FN, name, 'index.ts'), 'utf8');
  let js = nodeModule.stripTypeScriptTypes(src, { mode: 'strip' });
  const names = [];
  const values = [];
  for (const [, clause, from] of js.matchAll(IMPORT)) {
    let mod;
    if (from.startsWith('.')) {
      mod = await import(pathToFileURL(resolve(FN, name, from)).href);
    } else {
      mod = remote[from];
      if (!mod) throw new Error(`${name}: no fake for import '${from}'`);
    }
    const named = clause.match(/\{([^}]*)\}/);
    const def = clause.replace(/\{[^}]*\}/, '').replace(/,/g, '').trim();
    if (def) { names.push(def); values.push(mod.default); }
    if (named) {
      for (const part of named[1].split(',').map((x) => x.trim()).filter(Boolean)) {
        const [orig, alias] = part.split(/\s+as\s+/);
        names.push(alias ?? orig);
        values.push(mod[orig]);
      }
    }
  }
  js = js.replace(IMPORT, '');
  if (con) { names.push('console'); values.push(con); }
  let handler = null;
  const Deno = { env: { get: (k) => env[k] }, serve: (h) => { handler = h; } };
  const AsyncFunction = (async () => {}).constructor;
  await new AsyncFunction('Deno', ...names, js)(Deno, ...values);
  if (!handler) throw new Error(`${name}: Deno.serve was not called`);
  return handler;
}

/** The esm.sh Stripe default export: `new Stripe(...)` returns `impl`. */
export function fakeStripeModule(impl) {
  function Stripe() { return impl; }
  Stripe.createFetchHttpClient = () => ({});
  Stripe.createSubtleCryptoProvider = () => ({});
  return { default: Stripe };
}

/** The esm.sh supabase-js module: a client made with a user's Authorization header is `user`'s. */
export function fakeSupabaseModule(db, user = null) {
  return {
    createClient(_url, _key, opts) {
      if (opts?.global?.headers) return { auth: { getUser: async () => ({ data: { user } }) } };
      return db;
    },
  };
}

/**
 * An in-memory stand-in for the service-role supabase-js client, with the filters these functions
 * use applied as SQL would apply them (NULL never equals, never differs). `tables` maps a table
 * name to its rows (mutated in place). `fail(step)` -- step is '<table>.<op>' or 'rpc:<fn>' --
 * answers {error} for that call. `rpc` maps a function name to an implementation (args) => data.
 * Every call is logged in order in `db.log`.
 */
export function fakeDb(tables = {}, { fail = () => false, rpc = {} } = {}) {
  const log = [];
  let seq = 0;
  const rows = (t) => (tables[t] ??= []);
  const is = (a, b) => (b === null ? a === null || a === undefined : a === b);
  const tests = {
    eq: (r, c, v) => r[c] !== null && r[c] !== undefined && r[c] === v,
    neq: (r, c, v) => r[c] !== null && r[c] !== undefined && r[c] !== v,
    in: (r, c, v) => v.includes(r[c]),
    is: (r, c, v) => is(r[c], v),
    not: (r, c, [op, v]) => !(op === 'is' ? is(r[c], v) : tests[op](r, c, v)),
    gt: (r, c, v) => r[c] != null && r[c] > v,
    gte: (r, c, v) => r[c] != null && r[c] >= v,
    lt: (r, c, v) => r[c] != null && r[c] < v,
    lte: (r, c, v) => r[c] != null && r[c] <= v,
  };
  function query(table) {
    const call = { table, op: 'select', filters: [], payload: null, opts: null, returning: false, limit: null };
    const where = (r) => call.filters.every(([op, c, v]) => tests[op](r, c, v));
    const run = (mode) => {
      log.push(call);
      if (fail(`${table}.${call.op}`, call)) return { data: null, error: { message: `${table}.${call.op} refused (fake)` } };
      let out;
      if (call.op === 'select') {
        out = rows(table).filter(where);
      } else if (call.op === 'update') {
        out = rows(table).filter(where);
        for (const r of out) Object.assign(r, call.payload);
      } else if (call.op === 'insert') {
        const list = Array.isArray(call.payload) ? call.payload : [call.payload];
        out = list.map((p) => ({ id: `${table}-${++seq}`, ...p }));
        rows(table).push(...out);
      } else if (call.op === 'upsert') {
        const keys = String(call.opts?.onConflict ?? 'id').split(',').map((k) => k.trim());
        const list = Array.isArray(call.payload) ? call.payload : [call.payload];
        out = [];
        for (const p of list) {
          const hit = rows(table).find((r) => keys.every((k) => r[k] === p[k]));
          if (hit && call.opts?.ignoreDuplicates) continue;
          if (hit) { Object.assign(hit, p); out.push(hit); } else { const n = { id: `${table}-${++seq}`, ...p }; rows(table).push(n); out.push(n); }
        }
      } else if (call.op === 'delete') {
        out = rows(table).filter(where);
        tables[table] = rows(table).filter((r) => !where(r));
      }
      if (call.limit !== null) out = out.slice(0, call.limit);
      const copy = out.map((r) => ({ ...r }));
      if (mode === 'maybeSingle') return { data: copy[0] ?? null, error: null };
      if (mode === 'single') return copy.length === 1 ? { data: copy[0], error: null } : { data: null, error: { message: 'not exactly one row' } };
      if (call.op === 'select' || call.returning) return { data: copy, error: null };
      return { data: null, error: null };
    };
    const b = {
      select(cols) { if (call.op === 'select') call.cols = cols; else call.returning = true; return b; },
      insert(p) { call.op = 'insert'; call.payload = p; return b; },
      update(p) { call.op = 'update'; call.payload = p; return b; },
      upsert(p, o) { call.op = 'upsert'; call.payload = p; call.opts = o; return b; },
      delete() { call.op = 'delete'; return b; },
      limit(n) { call.limit = n; return b; },
      order() { return b; },
      maybeSingle() { return Promise.resolve(run('maybeSingle')); },
      single() { return Promise.resolve(run('single')); },
      then(res, rej) { return Promise.resolve(run('many')).then(res, rej); },
    };
    for (const op of ['eq', 'neq', 'in', 'is', 'gt', 'gte', 'lt', 'lte']) {
      b[op] = (c, v) => { call.filters.push([op, c, v]); return b; };
    }
    b.not = (c, op, v) => { call.filters.push(['not', c, [op, v]]); return b; };
    return b;
  }
  return {
    log,
    tables,
    from: (t) => query(t),
    async rpc(fn, args) {
      log.push({ rpc: fn, args });
      if (fail(`rpc:${fn}`)) return { data: null, error: { message: `${fn} refused (fake)` } };
      if (!rpc[fn]) return { data: null, error: { message: `no such function ${fn} (fake)` } };
      return { data: await rpc[fn](args), error: null };
    },
  };
}

/** A captured console for one test: { log, error, warn, lines }. */
export function quietConsole() {
  const lines = [];
  const rec = (lvl) => (...a) => lines.push([lvl, a.map(String).join(' ')]);
  return { lines, log: rec('log'), error: rec('error'), warn: rec('warn'), info: rec('info') };
}
