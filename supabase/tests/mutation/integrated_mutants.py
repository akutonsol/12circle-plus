#!/usr/bin/env python3
"""Integrated mutation runner (Phase 6 WP2). LOOPBACK ONLY; never a remote database.

    python3 -I supabase/tests/mutation/integrated_mutants.py --build      # build + stamp the template
    python3 -I supabase/tests/mutation/integrated_mutants.py --check      # pattern counts only
    python3 -I supabase/tests/mutation/integrated_mutants.py [ids...] [--json-out=F] [--no-baseline]

Each SQL mutant is applied to a FRESH copy of the template (migrations 000-<top>, built by the repo's
own harness build path and STAMPED with a hash of supabase/migrations -- the runner refuses to run on
a template whose stamp does not match the working tree). Kinds:
  'fn'    -- the LIVE function body (pg_get_functiondef) with `old` -> `new` (`old` exactly once)
  'sql'   -- a statement (drop / widen a policy, constraint, trigger; grant to a role)
  'steps' -- several 'fn' / 'sql' steps applied together (a PAIR: both layers of a twin guard)
Then every named harness runs against that copy (no --build). Every FAIL| row is recorded.
  KILLED       a FAIL row whose id starts with one of the spec's `expect` prefixes (or any FAIL row
               when the spec declares no `expect`)  -- the introduced defect was detected
  KILLED-OTHER only rows the spec did not expect failed -- reported separately for review, never
               merged into KILLED in the summary
  SURVIVED     every harness printed ALL n PASSED
  ERRORED      a harness stopped without FAIL rows (never counted as killed)
  INVALID      the mutation could not be applied (pattern count != 1, or the SQL was refused)
A spec may carry "class": "over-strict" (it makes a rule STRICTER; it is expected to be killed by a
positive-control row). Over-strict mutants are reported in their own column.
JS mutants: supabase/functions + supabase/tests/functions (+ migrations, app config) are copied to a
scratch tree, `old` -> `new` is applied to one file (exactly once), and the named node tests run there.

Baseline: before the mutants, EACH harness runs on its OWN fresh copy, TWICE (flaky / order-dependent
rows stop the run); the JS tests run twice too.
"""
import hashlib, json, os, re, shutil, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, '..', '..', '..'))
LOCAL = os.path.join(REPO, 'supabase', 'tests', 'local')
MIGS = os.path.join(REPO, 'supabase', 'migrations')
E = os.environ.get('CPLUS_E', '/Users/dmac/.claude/projects/-Users-dmac-Documents-projects-12circle-plus/cplus-run/p4/E')
PORT = os.environ.get('QAX_PGPORT', '55433')
PSQL = [E, 'psql', '-h', '127.0.0.1', '-p', PORT, '-U', 'postgres', '-X', '-tA', '-q']
TPL = os.environ.get('MUT_TEMPLATE', 'p6mut_base')
MUT = os.environ.get('MUT_DB', 'p6mut')
TOP = os.environ.get('MUT_TOP', '245')
for v in ('QA_DB_URL', 'QA_DIRECT_DB_URL', 'QA_URL', 'QA_SERVICE', 'QA_ANON', 'DATABASE_URL', 'SUPABASE_DB_URL'):
    if os.environ.get(v):
        sys.exit(f'refusing: {v} is set')
CLEAN_ENV = {k: v for k, v in os.environ.items() if not k.startswith('QA_') and k not in ('DATABASE_URL', 'SUPABASE_DB_URL')}


def q(db, sql):
    return subprocess.run(PSQL + ['-d', db, '-v', 'ON_ERROR_STOP=1', '-c', sql], capture_output=True, text=True)


def migrations_hash():
    h = hashlib.sha256()
    for f in sorted(os.listdir(MIGS)):
        if re.match(r'^\d{3}_.*\.sql$', f) and f[:3] <= TOP:
            h.update(f.encode()); h.update(open(os.path.join(MIGS, f), 'rb').read())
    return h.hexdigest()[:16]


def template_stamp():
    r = q('postgres', f"select coalesce(shobj_description(oid, 'pg_database'), '') from pg_database where datname = '{TPL}'")
    return r.stdout.strip()


HARNESS_ENV = {}   # harness name -> extra env (e.g. MIN_RESULTS on a template without a harness's own fixture)


def harness(name, db):
    path = os.path.join(LOCAL, f'{name}_replay.sh')
    r = subprocess.run(['bash', path], cwd=REPO, capture_output=True, text=True,
                       env={**CLEAN_ENV, **HARNESS_ENV.get(name, {}), 'QAX_DB': db}, timeout=900)
    out = r.stdout + r.stderr
    fails = [l for l in out.splitlines() if l.startswith('FAIL|')]
    allp = re.search(r'ALL (\d+) PASSED', out)
    if fails:
        return 'FAIL', fails
    if allp and r.returncode == 0:
        return 'PASS', [allp.group(0)]
    return 'ERROR', [out.strip().splitlines()[-1][:160] if out.strip() else f'rc={r.returncode}']


def fresh_copy():
    r = subprocess.run(PSQL + ['-d', 'postgres', '-c', f'drop database if exists {MUT}',
                               '-c', f'create database {MUT} template {TPL}'], capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f'could not copy {TPL}: {r.stderr.strip()[:200]}')


def step_sql(step):
    if step['kind'] == 'sql':
        return step['sql'], None
    r = q(TPL, f"select pg_get_functiondef('{step['fn']}'::regprocedure)")
    if r.returncode != 0:
        return None, f"no function {step['fn']}: {r.stderr.strip()[:100]}"
    n = r.stdout.count(step['old'])
    if n != 1:
        return None, f"pattern count {n} in {step['fn']}"
    return r.stdout.replace(step['old'], step['new']) + ';', None


def classify(m, fails):
    ids = [f.split('|')[1] if f.count('|') >= 1 else f for f in fails]
    exp = m.get('expect')
    if not exp:
        return 'KILLED', ids
    hit = [i for i in ids if any(i.startswith(e) for e in exp)]
    return ('KILLED', hit) if hit else ('KILLED-OTHER', ids)


def run_sql_mutant(m):
    steps = m['steps'] if m['kind'] == 'steps' else [m]
    sqls = []
    for st in steps:
        s, err = step_sql(st)
        if err:
            return 'INVALID', err, []
        sqls.append(s)
    fresh_copy()
    for s in sqls:
        r = q(MUT, s)
        if r.returncode != 0:
            return 'INVALID', f'mutation refused: {r.stderr.strip()[:120]}', []
    all_fails, errs, passes = [], [], []
    for h in m['harness']:
        st, rows = harness(h, MUT)
        if st == 'FAIL':
            all_fails += rows
        elif st == 'ERROR':
            errs.append(f'{h}: {rows[0]}')
        else:
            passes.append(f'{h}: {rows[0]}')
    if all_fails:
        status, ids = classify(m, all_fails)
        return status, '; '.join(r[:120] for r in all_fails[:6]), ids
    if errs:
        return 'ERRORED', '; '.join(errs), []
    return 'SURVIVED', '; '.join(passes), []


def run_js_mutant(m, scratch):
    target = os.path.join(scratch, m['file'])
    src = open(target, encoding='utf-8').read()
    n = src.count(m['old'])
    if n != 1:
        return 'INVALID', f'pattern count {n}', []
    open(target, 'w', encoding='utf-8').write(src.replace(m['old'], m['new']))
    try:
        r = subprocess.run(['node', '--test', *m['tests']], cwd=scratch, capture_output=True, text=True,
                           env=CLEAN_ENV, timeout=600)
        out = r.stdout
        fail = re.search(r'^# fail (\d+)', out, re.M)
        notok = [re.sub(r'^not ok \d+ - ', '', l) for l in out.splitlines() if l.startswith('not ok')]
        if fail and int(fail.group(1)) > 0:
            status, ids = classify(m, [f'FAIL|{t}' for t in notok])
            return status, '; '.join(t[:110] for t in notok[:6]), ids
        if r.returncode == 0:
            p = re.search(r'^# pass (\d+)', out, re.M)
            return 'SURVIVED', f"pass={p.group(1) if p else '?'}", []
        return 'ERRORED', out.strip().splitlines()[-1][:140] if out.strip() else f'rc={r.returncode}', []
    finally:
        open(target, 'w', encoding='utf-8').write(src)


def build():
    r = subprocess.run(['bash', os.path.join(LOCAL, 'required_functions_replay.sh'), '--build', TOP], cwd=REPO,
                       capture_output=True, text=True, env={**CLEAN_ENV, 'QAX_DB': TPL}, timeout=1800)
    print(r.stdout.strip().splitlines()[0] if r.stdout.strip() else r.stderr[-300:])
    if r.returncode != 0:
        sys.exit(1)
    stamp = f'migrations:{migrations_hash()}'
    q('postgres', f"comment on database {TPL} is '{stamp}'")
    print(f'STAMP|{TPL}|{stamp}')
    sys.exit(0)


def main():
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    if '--build' in sys.argv:
        build()
    json_out = next((a.split('=', 1)[1] for a in sys.argv[1:] if a.startswith('--json-out=')), None)
    specs = []
    for f in sorted(os.listdir(HERE)):
        if f.startswith('specs_') and f.endswith('.json'):
            specs += json.load(open(os.path.join(HERE, f)))['mutants']
    if args:
        specs = [m for m in specs if m['id'] in args]
    for m in specs:
        for h, extra in (m.get('harness_env') or {}).items():
            HARNESS_ENV.setdefault(h, {}).update(extra)
    if '--check' in sys.argv:
        bad = 0
        for m in specs:
            steps = m['steps'] if m.get('kind') == 'steps' else [m]
            for st in steps:
                if m['type'] == 'js':
                    n = open(os.path.join(REPO, m['file']), encoding='utf-8').read().count(m['old'])
                elif st['kind'] == 'fn':
                    r = q(TPL, f"select pg_get_functiondef('{st['fn']}'::regprocedure)")
                    n = r.stdout.count(st['old']) if r.returncode == 0 else -1
                else:
                    n = 1
                if n != 1:
                    bad += 1
                    print(f"CHECK|{m['id']}|count={n}")
        print(f'# check: {len(specs)} specs, {bad} with a pattern count other than 1')
        sys.exit(1 if bad else 0)
    want = f'migrations:{migrations_hash()}'
    have = template_stamp()
    if have != want:
        sys.exit(f'template {TPL} stamp {have!r} does not match the working tree {want!r}: run --build')
    sha = subprocess.run(['git', 'rev-parse', '--short', 'HEAD'], cwd=REPO, capture_output=True, text=True).stdout.strip()
    dirty = subprocess.run(['git', 'status', '--porcelain', '--', 'supabase'], cwd=REPO, capture_output=True, text=True).stdout.strip()
    print(f'# head {sha}{" (DIRTY supabase/)" if dirty else ""}  template {TPL} {have} (000-{TOP})  mutants {len(specs)}', flush=True)

    sql_h = sorted({h for m in specs if m['type'] == 'sql' for h in m['harness']})
    if '--no-baseline' not in sys.argv:
        for h in sql_h:
            for rnd in (1, 2):
                fresh_copy()
                st, rows = harness(h, MUT)
                print(f'BASELINE|{h}|run{rnd}|{st}|{rows[0][:120]}', flush=True)
                if st != 'PASS':
                    sys.exit(f'baseline not green for {h} (run {rnd}); stopping')
    scratch = None
    if any(m['type'] == 'js' for m in specs):
        scratch = tempfile.mkdtemp(prefix='p6jsmut_', dir=os.environ.get('TMPDIR'))
        for sub in ('supabase/functions', 'supabase/tests/functions', 'supabase/migrations', 'apps/mobile/lib/core/config'):
            shutil.copytree(os.path.join(REPO, sub), os.path.join(scratch, sub))
        js_tests = sorted({t for m in specs if m['type'] == 'js' for t in m['tests']})
        if '--no-baseline' not in sys.argv:
            for rnd in (1, 2):
                r = subprocess.run(['node', '--test', *js_tests], cwd=scratch, capture_output=True, text=True, env=CLEAN_ENV)
                counts = re.findall(r'^# (?:pass|fail) [0-9]+', r.stdout, re.M)
                print(f"BASELINE|js|run{rnd}|{'PASS' if r.returncode == 0 else 'FAIL'}|{counts}", flush=True)
                if r.returncode != 0:
                    sys.exit('JS baseline not green; stopping')
    results = []
    for m in specs:
        t0 = time.time()
        st, detail, ids = run_sql_mutant(m) if m['type'] == 'sql' else run_js_mutant(m, scratch)
        cls = m.get('class', 'weakening')
        print(f"{st}|{m['id']}|{m['domain']}|{cls}|{detail}", flush=True)
        results.append({'id': m['id'], 'domain': m['domain'], 'type': m['type'], 'class': cls, 'status': st,
                        'killer_rows': ids, 'detail': detail, 'what': m.get('what', ''),
                        'seconds': round(time.time() - t0, 1)})
    if scratch:
        shutil.rmtree(scratch, ignore_errors=True)   # this run's own scratch copy only
    summary = {}
    for r in results:
        key = r['status'] if r['class'] != 'over-strict' else f"{r['status']} (over-strict)"
        summary.setdefault(r['domain'], {}).setdefault(key, 0)
        summary[r['domain']][key] += 1
    print('# SUMMARY ' + json.dumps(summary, sort_keys=True))
    if json_out:
        json.dump({'head': sha, 'dirty': bool(dirty), 'template': TPL, 'stamp': have, 'top': TOP,
                   'results': results, 'summary': summary}, open(json_out, 'w'), indent=1)


if __name__ == '__main__':
    main()
