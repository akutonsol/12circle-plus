#!/usr/bin/env python3
"""Integrated mutation runner (Phase 6 WP2). LOOPBACK ONLY; never a remote database.

    python3 -I supabase/tests/mutation/integrated_mutants.py --build      # build the template once
    python3 -I supabase/tests/mutation/integrated_mutants.py [ids...]     # run SQL + JS mutants

SQL mutants are applied to a FRESH copy of the template database (migrations 000-<top> built by
the repo's own harness build path), never to a migration file:
  * kind 'fn'  -- take the LIVE function body (pg_get_functiondef), replace `old` with `new`
                  (`old` must occur exactly once, else the mutant is INVALID), CREATE OR REPLACE it;
  * kind 'sql' -- execute a statement (drop a policy, a constraint, a trigger; grant to a role).
Then each named harness runs against that copy (no --build), and the mutant is classified:
  KILLED     at least one harness printed a FAIL| row  (the defect was demonstrably detected)
  SURVIVED   every named harness printed ALL n PASSED
  ERRORED    a harness stopped without FAIL rows (PSQL-ERROR, TOO-FEW...) -- investigated by hand,
             never counted as killed
  INVALID    the mutation could not be applied (pattern count != 1, or the SQL was refused)
JS mutants: the repo's supabase/functions + supabase/tests/functions are copied to a scratch tree,
`old` -> `new` is applied to one file (exactly once), and the named node test files run there.
  KILLED = a test failed; SURVIVED = all passed; INVALID = pattern count != 1.

Output: one line per mutant `STATUS|id|domain|detail` and a JSON summary (--json-out).
The baseline (no mutation) must be all-green first, or the run stops.
"""
import json, os, re, shutil, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, '..', '..', '..'))
LOCAL = os.path.join(REPO, 'supabase', 'tests', 'local')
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


def harness(name, db):
    path = os.path.join(LOCAL, f'{name}_replay.sh')
    r = subprocess.run(['bash', path], cwd=REPO, capture_output=True, text=True,
                       env={**CLEAN_ENV, 'QAX_DB': db}, timeout=900)
    out = r.stdout + r.stderr
    fails = [l for l in out.splitlines() if l.startswith('FAIL|')]
    allp = re.search(r'ALL (\d+) PASSED', out)
    if fails:
        return 'FAIL', fails[0][:140]
    if allp and r.returncode == 0:
        return 'PASS', allp.group(0)
    return 'ERROR', out.strip().splitlines()[-1][:140] if out.strip() else f'rc={r.returncode}'


def fresh_copy():
    r = subprocess.run(PSQL + ['-d', 'postgres', '-c', f'drop database if exists {MUT}',
                               '-c', f'create database {MUT} template {TPL}'], capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f'could not copy {TPL}: {r.stderr.strip()[:200]}')


def run_sql_mutant(m):
    if m['kind'] == 'fn':
        r = q(TPL, f"select pg_get_functiondef('{m['fn']}'::regprocedure)")
        if r.returncode != 0:
            return 'INVALID', f"no function {m['fn']}: {r.stderr.strip()[:100]}"
        src = r.stdout
        n = src.count(m['old'])
        if n != 1:
            return 'INVALID', f'pattern count {n}'
        sql = src.replace(m['old'], m['new']) + ';'
    else:
        sql = m['sql']
    fresh_copy()
    r = q(MUT, sql)
    if r.returncode != 0:
        return 'INVALID', f'mutation refused: {r.stderr.strip()[:120]}'
    results = []
    for h in m['harness']:
        st, detail = harness(h, MUT)
        results.append((h, st, detail))
        if st == 'FAIL':
            return 'KILLED', f'{h}: {detail}'
    if all(st == 'PASS' for _, st, _ in results):
        return 'SURVIVED', '; '.join(f'{h}: {d}' for h, _, d in results)
    return 'ERRORED', '; '.join(f'{h}: {st} {d}' for h, st, d in results)


def run_js_mutant(m, scratch):
    target = os.path.join(scratch, m['file'])
    src = open(target, encoding='utf-8').read()
    n = src.count(m['old'])
    if n != 1:
        return 'INVALID', f'pattern count {n}'
    open(target, 'w', encoding='utf-8').write(src.replace(m['old'], m['new']))
    try:
        r = subprocess.run(['node', '--test', *m['tests']], cwd=scratch, capture_output=True, text=True,
                           env=CLEAN_ENV, timeout=600)
        out = r.stdout
        fail = re.search(r'^# fail (\d+)', out, re.M)
        notok = [l for l in out.splitlines() if l.startswith('not ok')]
        if fail and int(fail.group(1)) > 0:
            return 'KILLED', notok[0][:140] if notok else f'fail={fail.group(1)}'
        if r.returncode == 0:
            p = re.search(r'^# pass (\d+)', out, re.M)
            return 'SURVIVED', f"pass={p.group(1) if p else '?'}"
        return 'ERRORED', out.strip().splitlines()[-1][:140] if out.strip() else f'rc={r.returncode}'
    finally:
        open(target, 'w', encoding='utf-8').write(src)


def build():
    # the repo's own build path: shim + platform default privileges + migrations 000-TOP
    r = subprocess.run(['bash', os.path.join(LOCAL, 'required_functions_replay.sh'), '--build', TOP], cwd=REPO,
                       capture_output=True, text=True, env={**CLEAN_ENV, 'QAX_DB': TPL}, timeout=1800)
    print(r.stdout.strip().splitlines()[0] if r.stdout.strip() else r.stderr[-300:])
    sys.exit(0 if r.returncode == 0 else 1)


def main():
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    if '--build' in sys.argv:
        build()
    json_out = None
    for a in sys.argv[1:]:
        if a.startswith('--json-out='):
            json_out = a.split('=', 1)[1]
    specs = []
    for f in sorted(os.listdir(HERE)):
        if f.startswith('specs_') and f.endswith('.json'):
            specs += json.load(open(os.path.join(HERE, f)))['mutants']
    if args:
        specs = [m for m in specs if m['id'] in args]
    if '--check' in sys.argv:            # pattern counts only; runs nothing
        bad = 0
        for m in specs:
            if m['type'] == 'sql' and m['kind'] == 'fn':
                r = q(TPL, f"select pg_get_functiondef('{m['fn']}'::regprocedure)")
                n = r.stdout.count(m['old']) if r.returncode == 0 else -1
            elif m['type'] == 'js':
                n = open(os.path.join(REPO, m['file']), encoding='utf-8').read().count(m['old'])
            else:
                n = 1
            if n != 1:
                bad += 1
                print(f"CHECK|{m['id']}|count={n}")
        print(f'# check: {len(specs)} specs, {bad} with a pattern count other than 1')
        sys.exit(1 if bad else 0)
    sha = subprocess.run(['git', 'rev-parse', '--short', 'HEAD'], cwd=REPO, capture_output=True, text=True).stdout.strip()
    print(f'# head {sha}  template {TPL} (000-{TOP})  mutants {len(specs)}', flush=True)

    # baseline: every harness named by a SQL mutant passes on an unmutated copy
    sql_h = sorted({h for m in specs if m['type'] == 'sql' for h in m['harness']})
    if '--no-baseline' not in sys.argv and sql_h:
        fresh_copy()
        for h in sql_h:
            st, d = harness(h, MUT)
            print(f'BASELINE|{h}|{st}|{d}', flush=True)
            if st != 'PASS':
                sys.exit(f'baseline not green for {h}; stopping')
    scratch = None
    if any(m['type'] == 'js' for m in specs):
        scratch = tempfile.mkdtemp(prefix='p6jsmut_', dir=os.environ.get('TMPDIR'))
        for sub in ('supabase/functions', 'supabase/tests/functions', 'supabase/migrations', 'apps/mobile/lib/core/config'):
            shutil.copytree(os.path.join(REPO, sub), os.path.join(scratch, sub))
        js_tests = sorted({t for m in specs if m['type'] == 'js' for t in m['tests']})
        if '--no-baseline' not in sys.argv:
            r = subprocess.run(['node', '--test', *js_tests], cwd=scratch, capture_output=True, text=True, env=CLEAN_ENV)
            print(f"BASELINE|js|{'PASS' if r.returncode == 0 else 'FAIL'}|{re.findall(r'^# (?:pass|fail) [0-9]+', r.stdout, re.M)}", flush=True)
            if r.returncode != 0:
                sys.exit('JS baseline not green; stopping')
    results = []
    for m in specs:
        t0 = time.time()
        st, detail = run_sql_mutant(m) if m['type'] == 'sql' else run_js_mutant(m, scratch)
        line = f"{st}|{m['id']}|{m['domain']}|{detail}"
        print(line, flush=True)
        results.append({**{k: m[k] for k in ('id', 'domain', 'type')}, 'status': st, 'detail': detail,
                        'what': m.get('what', ''), 'seconds': round(time.time() - t0, 1)})
    if scratch:
        shutil.rmtree(scratch, ignore_errors=True)   # our own scratch copy only
    summary = {}
    for r in results:
        summary.setdefault(r['domain'], {}).setdefault(r['status'], 0)
        summary[r['domain']][r['status']] += 1
    print('# SUMMARY ' + json.dumps(summary, sort_keys=True))
    if json_out:
        json.dump({'head': sha, 'template': TPL, 'top': TOP, 'results': results, 'summary': summary},
                  open(json_out, 'w'), indent=1)


if __name__ == '__main__':
    main()
