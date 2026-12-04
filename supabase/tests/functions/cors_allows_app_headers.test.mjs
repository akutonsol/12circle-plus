// Every Edge Function's CORS preflight must allow every header the app sends with each request.
// Phase 5 integration review IR-5: migration 236's minimum-app-build gate made the app send
// `x-app-build` on every Supabase request (Supabase.initialize(headers: appBuildHeaders)), which
// supabase_flutter also attaches to functions.invoke. On Flutter web the browser preflights that
// header; a function whose Access-Control-Allow-Headers omits it fails every call.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync, existsSync, statSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..', '..', '..');
const fnDir = join(root, 'supabase', 'functions');
const appBuild = readFileSync(join(root, 'apps', 'mobile', 'lib', 'core', 'config', 'app_build.dart'), 'utf8');
const m = appBuild.match(/const String appBuildHeader = '([^']+)'/);

test('the app declares the build header it sends', () => {
  assert.ok(m, 'appBuildHeader constant not found in app_build.dart');
});

const appHeaders = ['authorization', 'x-client-info', 'apikey', 'content-type', m ? m[1].toLowerCase() : 'x-app-build'];

for (const name of readdirSync(fnDir)) {
  const file = join(fnDir, name, 'index.ts');
  if (!existsSync(file)) continue;
  const src = readFileSync(file, 'utf8');
  const decl = src.match(/'Access-Control-Allow-Headers'\s*:\s*'([^']*)'/);
  if (!decl) continue;
  test(`${name}: CORS allows every header the app sends`, () => {
    const allowed = decl[1].split(',').map((h) => h.trim().toLowerCase());
    const missing = appHeaders.filter((h) => !allowed.includes(h));
    assert.deepEqual(missing, [], `${name} preflight would refuse: ${missing.join(', ')}`);
  });
}

// Re-review RR-6: a function the app invokes must not silently drop out of this check because its CORS
// declaration is written in a shape the regex above does not parse (double quotes, a shared helper...).
function dartFiles(dir) {
  const out = [];
  for (const n of readdirSync(dir)) {
    const f = join(dir, n);
    if (statSync(f).isDirectory()) out.push(...dartFiles(f));
    else if (n.endsWith('.dart')) out.push(f);
  }
  return out;
}
const invoked = new Set();
for (const f of dartFiles(join(root, 'apps', 'mobile', 'lib'))) {
  for (const m of readFileSync(f, 'utf8').matchAll(/\.invoke\(\s*['"]([a-z0-9-]+)['"]/g)) invoked.add(m[1]);
}
test('the app invokes Edge Functions by name (the scan below is not empty)', () => {
  assert.ok(invoked.size >= 10, `found only ${invoked.size} invoked functions`);
});
for (const name of [...invoked].sort()) {
  test(`${name} (invoked by the app) declares a CORS Allow-Headers this test can read`, () => {
    const file = join(fnDir, name, 'index.ts');
    assert.ok(existsSync(file), `${name}/index.ts not found`);
    assert.match(readFileSync(file, 'utf8'), /'Access-Control-Allow-Headers'\s*:\s*'[^']*'/,
      `${name}: no parseable Access-Control-Allow-Headers declaration`);
  });
}
