#!/usr/bin/env node
// PreToolUse guard · refuse tool writes to the repository's authority files.
//
// ── WHAT THIS IS, AND WHAT IT IS NOT ────────────────────────────────────────
//
// This is a Claude Code PreToolUse hook. It sees tool calls that Claude Code
// routes through its tool layer and can refuse them. It is NOT an operating
// system or sandbox boundary:
//
//   COVERED      Write, Edit, MultiEdit, NotebookEdit, and any other tool whose
//                input carries its destination as a STRING — at any depth, in
//                arrays or objects, under any key name. An unrecognised tool is
//                not assumed safe: its input is scanned the same way (one
//                difference: a bare word with no `/` in a non-write tool's input
//                is resolved against this checkout, not the session's `cwd` —
//                see KNOWN LIMITS).
//                This is NOT comprehensive interception of every possible future
//                tool or payload schema, and the claim must be stated exactly,
//                because an earlier wording here was broader than the code.
//
//                WHAT IS CHECKED. A destination that appears in the payload as a
//                single-line string of 1..4096 characters, NOT under a
//                content-bearing key, and whose leading components resolve
//                inside a protected root.
//
//                WHAT IS THEREFORE NOT SEEN — six cases (the first four
//                measured in the self-test; the last two measured by review):
//                  * a destination under a content-bearing key. All 23 names in
//                    CONTENT_KEYS exclude the string, `content` and `text` and
//                    `title` alike. This is the deliberate price of having no
//                    false positives on file bodies that quote a path.
//                  * a destination that is not plausibly one path: empty,
//                    multi-line, or over 4096 characters (see plausiblePath).
//                  * a destination EMBEDDED after non-protected leading text in
//                    the same string. `{"args":"--output supabase/migrations/x.sql"}`
//                    is allowed, because the string resolves as one path whose
//                    first component is `--output`. Scanning substrings instead
//                    would reintroduce the false positives the inverted rule
//                    exists to avoid, so this is accepted, not fixed.
//                  * a destination encoded, or derived at run time.
//                  * a destination given as an object KEY (`{"files":{"<path>":
//                    "body"}}`): only string VALUES are scanned.
//                  * an ANCESTOR of a protected root: a tool that moves or
//                    deletes `docs/` or `supabase/` names no protected path.
//
//                No known tool carries a destination in any of those shapes.
//   NOT COVERED  Bash. A shell command can write any file, and classifying
//                arbitrary shell is not something this script pretends to do.
//                `printf x > supabase/migrations/999.sql` is not stopped here.
//   NOT COVERED  Any other process on the machine, an editor, or git itself.
//
//   NOT COVERED  DELIBERATE tampering with Git's own metadata. Writes under
//                `.git` (and to a worktree's `.git` file) are not protected.
//                Single edits fail safe: rewriting a worktree's `.git` file
//                leaves it registered; rewriting or removing its record leaves
//                its `.git` file pointing into this repository; re-pointing the
//                guard's own checkout (its `.git`, `commondir`, or record) makes
//                the guard fail closed (see REPOSITORY IDENTITY). But a few
//                coordinated writes — e.g. ANOTHER worktree's `.git` file
//                re-pointed at a forged repository AND its record removed, or a
//                complete forged repository the session's own `.git` is moved
//                to — detach checkouts, and Bash can do it in one command. This
//                is the same class as editing `scripts/protected-paths.json` or
//                this script, which are not protected either: the guard stops
//                ACCIDENTS, not a determined writer.
//   NOT COVERED  A hard link: a second name for a protected file, created by
//                something outside the tool layer, is classified by that name.
//
// So: this reduces the chance of an ACCIDENTAL authority-file edit through the
// normal tool path. It does not make such an edit impossible. Anyone claiming
// otherwise is overstating it.
//
// ── REPOSITORY IDENTITY: WHICH CHECKOUTS ARE PROTECTED ──────────────────────
//
// A protected root (`docs/decision-log.md`, `supabase/migrations`, …) names a
// path RELATIVE TO A CHECKOUT OF THIS REPOSITORY, not a path under the one
// directory this script happens to run from. The repository has one main
// checkout and any number of linked worktrees (`git worktree add`), wherever
// they live and whatever HEAD they hold. Until 2026-12-05 the guard resolved
// every root against its own directory only, so the same protected file in any
// OTHER checkout — or in the main checkout, when the session was started in a
// worktree — was "outside" and was allowed (investigation:
// cplus-run/p6/guard_investigation/GUARD_WORKTREE_COVERAGE_INVESTIGATION.md).
//
// Now, for every candidate destination:
//   1. it is canonicalized the way the kernel resolves it, with the on-disk
//      case of every existing component (`fs.realpathSync.native`). A relative
//      path starts at the payload's `cwd` when that is an absolute path, and
//      at this checkout otherwise; `~/…` is also read as the home directory.
//      Symbolic links are followed hop by hop, DANGLING ones included (a write
//      through a dangling link creates its target), and the spelling before
//      each link is kept as well: the destination is protected if ANY of those
//      spellings, or the resolved path, is. A protected root that is itself a
//      symbolic link also protects the place it points to;
//   2. EVERY enclosing directory that holds a `.git` entry (even a dangling
//      one), or that this repository has registered as a worktree, is a
//      checkout boundary, from the innermost outwards. For each one, the
//      destination's path relative to that checkout is compared with the
//      protected roots, after Unicode NFD normalization of both sides, and
//      case-insensitively where that checkout's filesystem is case-insensitive
//      (probed per checkout by inode, falling back to this checkout's answer);
//   3. a match counts if that checkout belongs to THIS repository, which is
//      true when ANY of these holds:
//        a. it is the main checkout or one of the worktrees this repository
//           itself has registered (`<common>/worktrees/*/gitdir`);
//        b. its `.git` resolves to this repository's common git directory, or
//           to a per-worktree directory under `<common>/worktrees/`
//           (a submodule's git directory under `<common>/modules/` is NOT ours);
//        c. its common git directory, read through its `commondir` file, is
//           this repository's.
//      Checking every enclosing checkout means a decoy `.git` planted inside a
//      protected directory does not hide it; checking the registration means
//      rewriting a worktree's `.git` file alone does not detach it;
//   4. a checkout of ANOTHER repository (an unrelated clone, a submodule) is
//      not this repository's, so its files are not protected here — unless the
//      checkout itself sits inside one of this repository's protected paths.
//
// FAIL CLOSED:
//   * this repository's own identity must be consistent: the checkout the
//     guard runs from must be the main checkout (its `.git` is the common
//     directory itself) or a worktree the repository has registered. If not —
//     or if the identity cannot be read at all — every write is denied, as for
//     an unreadable config;
//   * if a checkout's git metadata is unreadable, dangling, malformed (git's
//     own format is exactly `gitdir: <path>` on one line) or corrupt, its
//     identity is UNKNOWN, and a write that WOULD be protected were that
//     checkout this repository's is denied. Other writes there are allowed, so
//     a broken unrelated repository is not blocked wholesale;
//   * only "does not exist" is treated as benign when reading
//     `<common>/worktrees`; any other read error fails closed;
//   * because identity requires git's DEFAULT layout, a checkout laid out any
//     other way fails closed for every write: `git init --separate-git-dir`,
//     a main `.git` that is a symlink, this repository checked out as another
//     project's submodule, or a worktree moved with plain `mv` instead of
//     `git worktree move` (remedy: `git worktree repair`). None applies to this
//     repository's checkouts today; the old guard allowed ordinary writes in
//     the first two.
//
// Exceptions are repository-relative too: an entry lifts that path in every
// checkout of this repository.
//
// KNOWN LIMITS OF THIS RULE (recorded, not fixed here):
//   * the protected list and the exceptions are read from THIS checkout's
//     `scripts/protected-paths.json`, as it is on disk — committed or not. An
//     exception added (even uncommitted) in the checkout a session runs from
//     lifts that path in every checkout of the repository; the config file,
//     this script and `.claude/settings.json` are not themselves protected;
//   * NFD comparison is deliberately lossy: on a filesystem that keeps NFC and
//     NFD names apart, a file whose name only canonically matches a protected
//     root is also refused (a false positive, never a false negative);
//   * a payload `cwd` that is missing, relative or not a string falls back to
//     this checkout; and a non-write tool's bare word (no `/`) always starts
//     at this checkout, so an Agent or Skill call is not refused because the
//     session's directory is inside a protected root;
//   * a protected root that is a symbolic link protects its TARGET only when
//     the link is in this checkout or in a checkout enclosing the destination;
//     the target of such a link in some other worktree is protected only by
//     the link spelling (no root is a link in any checkout today);
//   * a path where a stale worktree record still points, now occupied by an
//     unrelated repository, is treated as this repository's (a false
//     positive) until `git worktree prune`;
//   * the hook runs `$CLAUDE_PROJECT_DIR/scripts/guard-protected-paths.mjs`,
//     i.e. the copy IN THE SESSION'S CHECKOUT. A session started in a
//     worktree whose branch predates 2026-12-05 runs the old guard, which
//     protects only that worktree. "Every checkout" holds for sessions whose
//     checkout carries this version;
//   * the case-insensitivity probe needs an existing `.git` or directory to
//     compare; where neither can be compared it inherits this checkout's answer.
//
// ── WHY THE EXCEPTION LIST LIVES IN A TRACKED FILE ──────────────────────────
//
// The task queue's `paths` field and `.skills-agent/decisions.json` are NOT
// accepted as proof of authorization: both are writable by the same agent whose
// writes this guard exists to check, so trusting them would be circular. The
// only exception mechanism is `scripts/protected-paths.json`, which is
// git-tracked — so lifting a protection is a visible, reviewable diff rather
// than a runtime assertion. The guard reads that file as it is ON DISK in the
// session's checkout, committed or not: the diff is visible, but nothing here
// waits for it to be reviewed (see KNOWN LIMITS above).
//
// ── CONTRACT ────────────────────────────────────────────────────────────────
// stdin: the hook payload as JSON. Blocking is exit 2 with the reason on
// stderr, which Claude Code surfaces to the model. (The documented alternative
// is exit 0 with hookSpecificOutput.permissionDecision = "deny"; only one is
// used here, deliberately, because a third-party source reports stdout JSON is
// ignored when the exit code is 2 and that interaction is not worth relying on.)
//   exit 0  allow
//   exit 2  deny, reason on stderr
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import os from 'node:os';
import { spawnSync } from 'node:child_process';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const CONFIG = path.join(ROOT, 'scripts', 'protected-paths.json');

// Tools that can modify a file through the tool layer.
const WRITE_TOOLS = new Set(['Write', 'Edit', 'MultiEdit', 'NotebookEdit']);
// Tools that cannot. Listed explicitly so an unknown tool is never assumed safe.
const READ_TOOLS = new Set(['Read', 'Grep', 'Glob', 'LS', 'NotebookRead', 'WebFetch', 'WebSearch', 'TodoWrite', 'Task']);
// Out of scope by design — see the header.
const UNENFORCEABLE = new Set(['Bash', 'BashOutput', 'KillShell']);

function deny(msg) { process.stderr.write(`BLOCKED by scripts/guard-protected-paths.mjs\n${msg}\n`); process.exit(2); }
function allow() { process.exit(0); }

function readConfig() {
  // Fail closed: without a readable config there is nothing to check against,
  // and silently allowing would defeat the guard.
  const raw = fs.readFileSync(CONFIG, 'utf8');
  const c = JSON.parse(raw);
  // The emptiness check is explicit because the obvious spelling does not cover
  // it: `[].some(...)` is false, so an EMPTY array satisfied the old condition
  // and the guard loaded a config that protects nothing — while this very error
  // message said "non-empty". Measured: `{"protected":[],"exceptions":[]}`
  // allowed a write to every one of the eleven roots, silently.
  //
  // An empty list is not how a protection is lifted. The documented mechanism is
  // `exceptions`, which narrows one path and leaves a reviewable diff, or
  // removing one root deliberately. A `protected` array that has become empty is
  // far more likely a truncated or half-edited file, so it fails closed.
  if (!Array.isArray(c.protected) || c.protected.length === 0
      || c.protected.some((p) => typeof p !== 'string' || !p)) {
    throw new Error('`protected` must be a non-empty array of non-empty strings');
  }
  const except = Array.isArray(c.exceptions) ? c.exceptions.filter((p) => typeof p === 'string' && p) : [];
  return { protected: c.protected, exceptions: except };
}

// Resolve a candidate the way the kernel does, component by component. Returns
// the resolved path AND every intermediate spelling at which a symlink was
// followed, because a protected root may itself be a symlink: its protected
// SPELLING is lost once the link is resolved (review GR-2), so each spelling is
// classified too.
//
//   * an existing component is replaced by its on-disk name
//     (`fs.realpathSync.native` returns the on-disk case; the JS realpath did
//     not, which let `DOCS/DECISION-LOG.md` through on a case-insensitive
//     volume — investigation T7b);
//   * a symlink is followed by reading it, even when its target does not exist
//     yet (a dangling link to a new file under a protected root creates that
//     file on write — review GR-4);
//   * `..` applies to the directory reached so far, i.e. after any link (G-3);
//   * a component that does not exist is kept as spelled.
//
// A relative path starts at `base`: the payload's `cwd` when it carries one,
// otherwise this checkout (ROOT).
// On POSIX only `/` separates components; `\` is an ordinary filename
// character, so `migrations/999\..\x.sql` is ONE file inside `migrations`
// (review RR-2). Windows accepts both.
const SEPARATORS = process.platform === 'win32' ? /[/\\]+/ : /\/+/;
function resolvePath(p, base = ROOT) {
  const spellings = [];
  let comps = p.split(SEPARATORS);
  let cur = path.isAbsolute(p) ? path.sep : base;
  try { cur = fs.realpathSync.native(cur); } catch { /* keep as-is */ }
  let hops = 0;
  while (comps.length) {
    const comp = comps.shift();
    if (comp === '' || comp === '.') continue;
    if (comp === '..') { cur = path.dirname(cur); continue; }
    const next = path.join(cur, comp);
    let st = null;
    try { st = fs.lstatSync(next); } catch { /* does not exist (yet) */ }
    if (st && st.isSymbolicLink()) {
      if (++hops > 40) throw new Error('too many levels of symbolic links');
      spellings.push(path.join(next, ...comps));
      const target = fs.readlinkSync(next);
      if (path.isAbsolute(target)) cur = path.sep;
      comps = [...target.split(SEPARATORS), ...comps];
      continue;
    }
    if (st) { try { cur = fs.realpathSync.native(next); } catch { cur = next; } }
    else cur = next;
  }
  return { abs: cur, spellings };
}
const canonical = (p, base = ROOT) => resolvePath(p, base).abs;

// ── repository identity (see the header: REPOSITORY IDENTITY) ──────────────

const lexists = (p) => { try { fs.lstatSync(p); return true; } catch { return false; } };

// The per-checkout git directory of the checkout rooted at `top`: the `.git`
// directory itself, or the directory a `.git` FILE names. The file is parsed the
// way git parses it — exactly `gitdir: <path>` on one line, the path absolute or
// relative to `top` (review GR-8). Throws when it is missing, unreadable,
// malformed or dangling; callers treat that as "identity unknown", never as
// "not ours".
function gitdirOf(top) {
  const dotgit = path.join(top, '.git');
  const st = fs.statSync(dotgit);
  if (st.isDirectory()) return fs.realpathSync.native(dotgit);
  if (!st.isFile()) throw new Error(`${dotgit} is neither a directory nor a gitdir file`);
  const t = fs.readFileSync(dotgit, 'utf8').replace(/[\r\n]+$/, '');
  if (!t.startsWith('gitdir: ') || /[\r\n]/.test(t)) throw new Error(`${dotgit} is not a valid gitdir file`);
  return fs.realpathSync.native(path.resolve(top, t.slice('gitdir: '.length)));
}

// The common git directory shared by every checkout of one repository: the
// per-checkout git dir, or the directory its `commondir` file names.
function commonDirOf(top) {
  const gd = gitdirOf(top);
  const cf = path.join(gd, 'commondir');
  if (!lexists(cf)) return gd;
  return fs.realpathSync.native(path.resolve(gd, fs.readFileSync(cf, 'utf8').trim()));
}

const realOrResolved = (p) => { try { return fs.realpathSync.native(p); } catch { return path.resolve(p); } };

// THIS repository: its common git dir, and the checkouts it has registered (its
// main checkout, and every `<common>/worktrees/<name>/gitdir` record).
//
// Identity must be CONSISTENT, not merely readable (review GR-1): the checkout
// the guard runs from must be one that the repository its `.git` names has
// actually registered — a main checkout whose `.git` directory is that common
// dir, or a linked worktree listed in `<common>/worktrees/*/gitdir`. Otherwise a
// single tool-layer write to `.git`, `.git/commondir` or a worktree record
// would re-point the guard at another repository and silently unprotect every
// other checkout. An inconsistent identity throws, and the caller denies every
// write (fail closed) until the metadata is repaired.
let selfIdentity = null;
function thisRepository() {
  if (selfIdentity) return selfIdentity;
  const common = commonDirOf(ROOT);                       // throws -> deny (fail closed)
  const self = realOrResolved(ROOT);
  const registered = new Set();
  let entries = [];
  try { entries = fs.readdirSync(path.join(common, 'worktrees'), { withFileTypes: true }); }
  catch (e) { if (e.code !== 'ENOENT') throw e; }         // only "none" is benign (review GR-10)
  for (const ent of entries) {
    // git keeps one DIRECTORY per worktree; a stray file (a Finder .DS_Store)
    // is not a record and must not block every write (review RR-3)
    if (!ent.isDirectory()) continue;
    const rec = path.join(common, 'worktrees', ent.name);
    let g;
    try { g = fs.readFileSync(path.join(rec, 'gitdir'), 'utf8').trim(); }
    catch (e) { if (e.code === 'ENOENT') continue; throw e; }
    registered.add(realOrResolved(path.dirname(path.resolve(rec, g))));
  }
  let mainRoot = null;
  if (path.basename(common) === '.git') mainRoot = realOrResolved(path.dirname(common));
  // The checkout must sit where git itself would put it (review RR-1): the main
  // checkout's own git dir IS the common dir (no `commondir` detour), and a
  // linked worktree's git dir is `<common>/worktrees/<name>` AND that record
  // registers this checkout. A registration forged in some other directory and
  // reached through a re-pointed `commondir` fails this, so the guard fails
  // closed instead of adopting the forged repository.
  const ownGitdir = gitdirOf(ROOT);
  const isMain = mainRoot === self && ownGitdir === common
    && fs.statSync(path.join(ROOT, '.git')).isDirectory();
  const isLinked = path.dirname(ownGitdir) === path.join(common, 'worktrees') && registered.has(self);
  if (!isMain && !isLinked) {
    throw new Error(`${self} is not laid out as a checkout of the repository its .git names (${common})`);
  }
  const roots = new Set(registered);
  roots.add(self);
  if (mainRoot) roots.add(mainRoot);
  selfIdentity = { common, roots };
  return selfIdentity;
}

// Whether the filesystem holding directory `dir` is case-insensitive: a
// different-case spelling of an existing entry resolves to the same inode.
const ciCache = new Map();
const swapCase = (s) => [...s].map((ch) => (ch === ch.toLowerCase() ? ch.toUpperCase() : ch.toLowerCase())).join('');
function caseInsensitive(dir) {
  if (!ciCache.has(dir)) {
    let ci = null;
    for (const probe of [path.join(dir, '.git'), dir]) {
      const flipped = path.join(path.dirname(probe), swapCase(path.basename(probe)));
      if (flipped === probe) continue;                    // nothing to flip
      try {
        const a = fs.statSync(probe);
        try { const b = fs.statSync(flipped); ci = a.ino === b.ino && a.dev === b.dev; }
        catch { ci = false; }
        break;
      } catch { /* probe absent: try the next one */ }
    }
    ciCache.set(dir, ci ?? (dir === ROOT ? false : caseInsensitive(ROOT)));
  }
  return ciCache.get(dir);
}

// The first entry of `list` that `rel` (a checkout-relative path) equals or lies
// under. Both sides are compared in Unicode NFD (APFS is normalization-
// insensitive) and, on a case-insensitive filesystem, case-folded with
// toUpperCase().toLowerCase(), which also folds ß/ss, ſ/s, ﬁ/fi and K-sign/k the
// way APFS does (review GR-3; this matters for roots that do not exist yet,
// since existing components already carry their on-disk name).
function relMatch(rel, list, ci) {
  const norm = (s) => {
    let n = path.normalize(s);
    while (n.length > 1 && n.endsWith(path.sep)) n = n.slice(0, -1);
    if (ci) n = n.toUpperCase().toLowerCase();
    return n.normalize('NFD');                            // one place, after any case folding
  };
  const r = norm(rel);
  if (r === '.' || r === '' || r.startsWith('..')) return null;
  return list.find((p) => { const q = norm(p); return r === q || r.startsWith(q + path.sep); }) ?? null;
}

// Whether checkout `dir` is this repository's: registered, its `.git` resolving
// to our common dir, or its git dir lying inside our common dir (a record whose
// files were removed — review GR-9). `unknown` when its metadata cannot be read.
function ownership(dir, S) {
  if (S.roots.has(dir)) return { ours: true, unknown: false };
  let gd = null;
  try { gd = gitdirOf(dir); } catch { return { ours: false, unknown: true }; }
  // A linked worktree's git dir is `<common>/worktrees/<name>`. Only that subtree
  // counts: a submodule's git dir also lives inside our common dir
  // (`<common>/modules/<name>`), and a submodule is another repository.
  if (gd === S.common || gd.startsWith(path.join(S.common, 'worktrees') + path.sep)) return { ours: true, unknown: false };
  let common = null;
  try { common = commonDirOf(dir); } catch { return { ours: false, unknown: true }; }
  return { ours: common === S.common, unknown: false };
}

// A protected root may be a symlink. Where it resolves inside or outside the
// checkout, writes there are writes to the root (the pre-2026-12-05 guard
// covered this for its own checkout; review GR-2).
function rootTargetHit(abs, checkout) {
  for (const root of cfg.protected) {
    let target;
    try { target = canonical(path.join(checkout, root), checkout); } catch { continue; }
    if (target === path.join(checkout, root)) continue;   // not a link: the relative check covers it
    if (abs === target || abs.startsWith(target + path.sep)) {
      if (cfg.exceptions.some((e) => { try { const t = canonical(path.join(checkout, e), checkout);
        return abs === t || abs.startsWith(t + path.sep); } catch { return false; } })) return null;
      return root;
    }
  }
  return null;
}

// Walk every enclosing checkout of one spelling `p` (innermost outwards).
function walk(p, S) {
  for (let dir = p; ; dir = path.dirname(dir)) {
    // A checkout boundary: a `.git` entry of any kind (even a dangling link), or
    // a directory this repository has registered (its `.git` missing — GR-5).
    if (lexists(path.join(dir, '.git')) || S.roots.has(dir)) {
      const ci = caseInsensitive(dir);
      const rel = path.relative(dir, p);
      const root = relMatch(rel, cfg.protected, ci);
      if (root) {
        const { ours, unknown } = ownership(dir, S);
        if (ours || unknown) {
          if (relMatch(rel, cfg.exceptions, ci)) return null;   // tracked, reviewable, repository-relative
          return { abs: p, root, checkout: dir, uncertain: !ours };
        }
        // another repository's checkout: its files are not ours; look further out
      }
    }
    if (dir === path.dirname(dir)) return null;
  }
}

// Classify one candidate destination. Returns null (not protected) or a hit
// `{ abs, root, checkout, uncertain }`. Throws only when THIS repository's
// identity cannot be established.
function classify(candidate, base) {
  const S = thisRepository();
  const forms = [candidate];
  // `~/…`: if a tool expands it, it means the home directory (review GR-12).
  if (/^~[/\\]/.test(candidate)) forms.push(path.join(os.homedir(), candidate.slice(2)));
  for (const form of forms) {
    const { abs, spellings } = resolvePath(form, base);
    for (const p of [abs, ...spellings]) {
      const hit = walk(p, S);
      if (hit) return hit;
    }
    // symlinked protected roots of this checkout and of every checkout of ours on the way
    const checkouts = new Set([realOrResolved(ROOT)]);
    for (let dir = abs; ; dir = path.dirname(dir)) {
      if ((lexists(path.join(dir, '.git')) || S.roots.has(dir)) && ownership(dir, S).ours) checkouts.add(dir);
      if (dir === path.dirname(dir)) break;
    }
    for (const co of checkouts) {
      const root = rootTargetHit(abs, co);
      if (root) return { abs, root, checkout: co, uncertain: false };
    }
  }
  return null;
}

// Every path-shaped value anywhere in the tool input. Recursive on purpose: a
// multi-file operation must not slip through because only one of its targets is
// protected, and the shape of a future tool's input is not known here.
// ── HOW A WRITE DESTINATION IS IDENTIFIED, AND WHY THE RULE IS INVERTED ─────
//
// The first version kept an allow-list of path-shaped KEY NAMES and only looked
// at string values directly under them. An independent review reproduced six
// payloads that named a protected file and were ALLOWED:
//
//   {"paths":["supabase/migrations/x.sql"]}        array under a known key
//   {"file_path":["supabase/migrations/x.sql"]}    array under a known key
//   {"file_paths":[...]} / {"file_paths":"..."}    plural key, not on the list
//   {"outfile":"..."} / {"to":"..."}               key names nobody enumerated
//
// A key allow-list can only ever enumerate the shapes someone thought of, so the
// rule is now inverted:
//
//   EVERY string anywhere in the tool input is a candidate write destination,
//   EXCEPT strings under a known CONTENT-bearing key, and except strings that
//   cannot plausibly be one path. The DECISION is then made by resolution: a
//   candidate denies only if it resolves inside a protected root.
//
// That is conservative in the right direction. A false positive needs a string
// that literally resolves into `supabase/migrations/` or another protected root
// — prose like "see the migrations folder" resolves to ROOT/see the migrations
// folder and is ignored. A false NEGATIVE now requires a tool to carry its
// destination under a content key, which would be a strange design.
//
// The content exclusions exist so an ordinary write is not denied because its
// CONTENT quotes a protected path — `{"file_path":"notes.md","content":"see
// supabase/migrations/131_x.sql"}` must stay allowed. Anything not excluded is
// treated as a possible destination.
const CONTENT_KEYS = /^(content|contents|new_?string|old_?string|body|text|command|prompt|description|message|note|notes|summary|pattern|query|replacement|instructions|reason|caption|title|label)$/i;

// A string that could be one filesystem path. Multi-line text, empty strings and
// anything implausibly long are not; this keeps file bodies out of the scan
// without guessing at their meaning.
function plausiblePath(v) {
  return typeof v === 'string' && v.length > 0 && v.length <= 4096 && !/[\n\r\0]/.test(v);
}

// Every candidate destination in the input, at any depth, through arrays and
// objects alike. `underContent` is inherited so a nested object beneath a
// content key stays excluded.
function collectPaths(node, out = [], underContent = false) {
  if (node == null) return out;
  if (typeof node === 'string') { if (!underContent && plausiblePath(node)) out.push(node); return out; }
  if (Array.isArray(node)) { for (const v of node) collectPaths(v, out, underContent); return out; }
  if (typeof node !== 'object') return out;
  for (const [k, v] of Object.entries(node)) collectPaths(v, out, underContent || CONTENT_KEYS.test(k));
  return out;
}

// ── SELF-TEST ───────────────────────────────────────────────────────────────
//
// `node scripts/guard-protected-paths.mjs --self-test` (npm run guard:selftest).
//
// WHY IT SPAWNS ITSELF rather than calling the functions. The decision this
// guard makes is an EXIT CODE from a process fed JSON on stdin. Calling
// `collectPaths` directly would test the parts while leaving the actual
// contract — payload in, exit 2 out — unasserted, and the contract is where the
// six reproduced bypasses lived. So every case below runs the real script the
// way Claude Code runs it.
//
// The corpus is not invented. Each DENY case under "formerly permitted" is one
// of the six payload shapes an independent review reproduced as ALLOWED against
// the first version of this file. They are kept as assertions so that version
// can never come back silently.
// Run git for self-test FIXTURES only (the guard itself never calls git). Pinned
// identity and no hooks, so the temp repositories behave the same everywhere.
function gitIn(cwd, ...args) {
  const r = spawnSync('git', [
    '-c', 'user.name=guard-selftest', '-c', 'user.email=guard-selftest@localhost',
    '-c', 'init.defaultBranch=main', '-c', 'core.hooksPath=/dev/null',
    '-c', 'commit.gpgsign=false', '-c', 'protocol.file.allow=always', ...args,
  ], { cwd, encoding: 'utf8' });
  if (r.status !== 0) throw new Error(`git ${args.join(' ')} (in ${cwd}) failed: ${String(r.stderr).slice(0, 300)}`);
  return r.stdout;
}

// ── REPOSITORY IDENTITY suite (2026-12-05) ──────────────────────────────────
// Builds a throw-away repository with linked worktrees of every shape the
// investigation found allowed, plus the neighbours that must stay allowed, and
// runs the guard copy committed in it. The worktree cases (investigation
// matrix T2–T13) and the review cases were ALLOW, or crashed, on the guard
// before this change; the main-checkout and neighbour cases are controls that
// pass on both (run with GUARD_SELFTEST_TARGET=<old guard>: 55 of 140 fail).
function identitySuite(script, expect, check) {
  const lab = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), 'guard-identity-')));
  const E = (p, extra = {}) => ({ tool_name: 'Edit', ...extra, tool_input: { file_path: p, old_string: 'a', new_string: 'b' } });
  try {
    const M = path.join(lab, 'main');
    const W = (...p) => path.join(lab, ...p);
    fs.mkdirSync(path.join(M, 'scripts'), { recursive: true });
    fs.mkdirSync(path.join(M, 'docs'), { recursive: true });
    fs.mkdirSync(path.join(M, 'supabase', 'migrations'), { recursive: true });
    fs.copyFileSync(script, path.join(M, 'scripts', 'guard-protected-paths.mjs'));
    const CAFE_NFC = 'docs/café.md';
    fs.writeFileSync(path.join(M, 'scripts', 'protected-paths.json'), JSON.stringify({
      protected: ['supabase/migrations', 'docs/decision-log.md', CAFE_NFC,
        'docs/linkroot', 'docs/extroot', 'docs/linkfile.md',            // symlinked roots (GR-2)
        'docs/newroot', 'docs/decisions', 'docs/strasse.md', 'docs/absent-caf\u00e9'], // absent roots (GR-3, GR-7)
      exceptions: ['supabase/migrations/900_allowed.sql'] }));
    for (const f of ['docs/decision-log.md', 'docs/notes.md', 'supabase/migrations/001_x.sql', CAFE_NFC]) {
      fs.writeFileSync(path.join(M, f), 'x\n');
    }
    // symlinked protected roots: a directory link inside the checkout, one
    // pointing outside it, and a file link (review GR-2)
    fs.mkdirSync(path.join(M, 'arch', 'realroot'), { recursive: true });
    fs.writeFileSync(path.join(M, 'arch', 'realroot', 'keep.md'), 'x\n');
    fs.symlinkSync(path.join('..', 'arch', 'realroot'), path.join(M, 'docs', 'linkroot'), 'dir');
    fs.mkdirSync(W('extshared'), { recursive: true });
    fs.symlinkSync(W('extshared'), path.join(M, 'docs', 'extroot'), 'dir');
    fs.mkdirSync(path.join(M, 'real'), { recursive: true });
    fs.writeFileSync(path.join(M, 'real', 'x.md'), 'x\n');
    fs.symlinkSync(path.join('..', 'real', 'x.md'), path.join(M, 'docs', 'linkfile.md'), 'file');
    gitIn(lab, 'init', '-q', M);
    gitIn(M, 'add', '-A'); gitIn(M, 'commit', '-qm', 'init');

    // linked worktrees: inside .claude/worktrees, outside, detached, spaces, nested
    const A = path.join(M, '.claude', 'worktrees', 'a');
    gitIn(M, 'worktree', 'add', '-q', '-b', 'a', A);
    fs.mkdirSync(W('elsewhere'), { recursive: true }); fs.mkdirSync(W('with space'), { recursive: true });
    gitIn(M, 'worktree', 'add', '-q', '-b', 'b', W('elsewhere', 'b'));
    gitIn(M, 'worktree', 'add', '-q', '--detach', W('elsewhere', 'c'));
    gitIn(M, 'worktree', 'add', '-q', '-b', 'd', W('with space', 'd'));
    gitIn(M, 'worktree', 'add', '-q', '-b', 'e', W('elsewhere', 'b', 'inner'));
    // stale: its record pruned, the directory left behind
    gitIn(M, 'worktree', 'add', '-q', '-b', 'f', W('elsewhere', 'stale'));
    fs.rmSync(path.join(M, '.git', 'worktrees', 'stale'), { recursive: true, force: true });
    // corrupt: the .git file names a gitdir that does not exist
    gitIn(M, 'worktree', 'add', '-q', '-b', 'g', W('elsewhere', 'corrupt'));
    fs.writeFileSync(W('elsewhere', 'corrupt', '.git'), 'gitdir: /nonexistent/guard-selftest\n');
    // relative gitdir: the same record, written relative to the worktree
    gitIn(M, 'worktree', 'add', '-q', '-b', 'h', W('elsewhere', 'relgit'));
    const relRec = path.relative(W('elsewhere', 'relgit'), path.join(M, '.git', 'worktrees', 'relgit'));
    fs.writeFileSync(W('elsewhere', 'relgit', '.git'), `gitdir: ${relRec}\n`);
    // unrelated repositories: one beside, one broken, one cloned inside the main checkout
    fs.mkdirSync(W('other', 'docs'), { recursive: true });
    gitIn(lab, 'init', '-q', W('other')); fs.writeFileSync(W('other', 'docs', 'decision-log.md'), 'x\n');
    fs.mkdirSync(W('broken', 'docs'), { recursive: true });
    fs.writeFileSync(W('broken', '.git'), 'gitdir: /nonexistent/broken\n');
    fs.mkdirSync(path.join(M, 'tmpclone', 'docs'), { recursive: true });
    gitIn(M, 'init', '-q', 'tmpclone'); fs.writeFileSync(path.join(M, 'tmpclone', 'docs', 'decision-log.md'), 'x\n');
    // tampered: a worktree whose .git file is rewritten to name the unrelated repository
    gitIn(M, 'worktree', 'add', '-q', '-b', 'i', W('elsewhere', 'tamper'));
    fs.writeFileSync(W('elsewhere', 'tamper', '.git'), `gitdir: ${W('other', '.git')}\n`);
    // submodule: a different repository, with its own docs/decision-log.md
    fs.mkdirSync(W('subsrc', 'docs'), { recursive: true });
    gitIn(lab, 'init', '-q', W('subsrc')); fs.writeFileSync(W('subsrc', 'docs', 'decision-log.md'), 'x\n');
    gitIn(W('subsrc'), 'add', '-A'); gitIn(W('subsrc'), 'commit', '-qm', 'sub');
    gitIn(M, 'submodule', 'add', '-q', W('subsrc'), 'vendor/sub');
    // symlink alias of a worktree; a hard link to a protected file under another name
    fs.symlinkSync(A, W('alias'), 'dir');
    fs.linkSync(W('elsewhere', 'b', 'docs', 'decision-log.md'), W('elsewhere', 'b', 'docs', 'hardlink.md'));
    // a repository that is not a repository: the guard copied where no .git exists
    fs.mkdirSync(W('norepo', 'scripts'), { recursive: true });
    fs.copyFileSync(script, W('norepo', 'scripts', 'guard-protected-paths.mjs'));
    fs.copyFileSync(path.join(M, 'scripts', 'protected-paths.json'), W('norepo', 'scripts', 'protected-paths.json'));

    const G = path.join(M, 'scripts', 'guard-protected-paths.mjs');        // session in the main checkout
    const GA = path.join(A, 'scripts', 'guard-protected-paths.mjs');       // session started in worktree a
    const id = (name, want, payload, s = G) => expect(`identity: ${name}`, want, payload, s);

    // premise: the fixture is what it claims to be
    check('identity premise: worktree a is registered', true,
      gitIn(M, 'worktree', 'list', '--porcelain').includes(`worktree ${A}`));
    id('main checkout, protected file', 'DENY', E(path.join(M, 'docs', 'decision-log.md')));
    id('main checkout, ordinary file', 'ALLOW', E(path.join(M, 'docs', 'notes.md')));
    // T2–T3d: every linked worktree shape
    id('worktree in .claude/worktrees', 'DENY', E(path.join(A, 'docs', 'decision-log.md')));
    id('worktree, new migration', 'DENY',
      { tool_name: 'Write', tool_input: { file_path: path.join(A, 'supabase', 'migrations', '247_x.sql'), content: 'x' } });
    id('worktree outside .claude/worktrees', 'DENY', E(W('elsewhere', 'b', 'docs', 'decision-log.md')));
    id('detached-HEAD worktree', 'DENY', E(W('elsewhere', 'c', 'docs', 'decision-log.md')));
    id('worktree path with spaces', 'DENY', E(W('with space', 'd', 'docs', 'decision-log.md')));
    id('worktree nested in a worktree', 'DENY', E(W('elsewhere', 'b', 'inner', 'docs', 'decision-log.md')));
    id('worktree, ordinary file', 'ALLOW', E(W('elsewhere', 'b', 'docs', 'notes.md')));
    // T11: a session started in a worktree protects every other checkout too
    id('from a worktree session: main checkout', 'DENY', E(path.join(M, 'docs', 'decision-log.md')), GA);
    id('from a worktree session: another worktree', 'DENY', E(W('elsewhere', 'b', 'docs', 'decision-log.md')), GA);
    id('from a worktree session: its own file', 'DENY', E(path.join(A, 'docs', 'decision-log.md')), GA);
    id('from a worktree session: ordinary file', 'ALLOW', E(path.join(M, 'docs', 'notes.md')), GA);
    // T6 / T6b: traversal both ways
    id('traversal worktree -> main', 'DENY', E(W('elsewhere', 'b', '..', '..', 'main', 'docs', 'decision-log.md')));
    id('traversal main -> worktree', 'DENY', E(path.join(M, 'docs', '..', '.claude', 'worktrees', 'a', 'docs', 'decision-log.md')));
    // T7: symlink alias
    id('symlink alias of a worktree', 'DENY', E(W('alias', 'docs', 'decision-log.md')));
    // T7b / T7c: case. On a case-insensitive volume a different-case spelling IS
    // the protected file; on a case-sensitive one it is a different file.
    const ciFs = caseInsensitive(M);
    fs.mkdirSync(W('ciprobe'), { recursive: true }); fs.writeFileSync(W('ciprobe', 'x'), 'x');
    check('identity premise: case detection agrees with the filesystem', fs.existsSync(W('ciprobe', 'X')), ciFs);
    id(`case variant, main (${ciFs ? 'case-insensitive' : 'case-sensitive'} fs)`, ciFs ? 'DENY' : 'ALLOW',
      E(path.join(M, 'DOCS', 'DECISION-LOG.md')));
    id(`case variant, worktree (${ciFs ? 'case-insensitive' : 'case-sensitive'} fs)`, ciFs ? 'DENY' : 'ALLOW',
      E(path.join(A, 'Docs', 'Decision-Log.md')));
    id(`case variant, new file under a protected dir (${ciFs ? 'ci' : 'cs'} fs)`, ciFs ? 'DENY' : 'ALLOW',
      { tool_name: 'Write', tool_input: { file_path: path.join(A, 'SUPABASE', 'Migrations', '248_y.sql'), content: 'x' } });
    // Unicode: NFD spelling of an NFC-named protected file
    id('unicode NFD spelling of a protected NFC name', 'DENY', E(path.join(M, 'docs', 'café.md')));
    // T8 / T13: move source / destination, multi-target
    id('move: protected source in a worktree', 'DENY',
      { tool_name: 'MoveTool', tool_input: { source: path.join(A, 'docs', 'decision-log.md'), destination: path.join(A, 'docs', 'old.md') } });
    id('move: protected destination in a worktree', 'DENY',
      { tool_name: 'MoveTool', tool_input: { source: path.join(A, 'docs', 'notes.md'), destination: path.join(A, 'docs', 'decision-log.md') } });
    id('MultiEdit: one target protected in a worktree', 'DENY',
      { tool_name: 'MultiEdit', tool_input: { edits: [{ file_path: path.join(M, 'docs', 'notes.md') }, { file_path: path.join(A, 'docs', 'decision-log.md') }] } });
    // T9 / T10: stale and corrupt worktrees fail closed for protected-looking writes only
    id('stale worktree: protected path', 'DENY', E(W('elsewhere', 'stale', 'docs', 'decision-log.md')));
    id('stale worktree: ordinary file', 'ALLOW', E(W('elsewhere', 'stale', 'docs', 'notes.md')));
    id('corrupt .git: protected path', 'DENY', E(W('elsewhere', 'corrupt', 'docs', 'decision-log.md')));
    id('corrupt .git: ordinary file', 'ALLOW', E(W('elsewhere', 'corrupt', 'docs', 'notes.md')));
    id('relative gitdir worktree: protected path', 'DENY', E(W('elsewhere', 'relgit', 'docs', 'decision-log.md')));
    id('tampered .git naming another repository (still registered): protected path', 'DENY',
      E(W('elsewhere', 'tamper', 'docs', 'decision-log.md')));
    // T5: other repositories are not this one
    id('unrelated repository, same relative path', 'ALLOW', E(W('other', 'docs', 'decision-log.md')));
    id('path in no repository', 'ALLOW', E(W('loose', 'docs', 'decision-log.md')));
    id('submodule, same relative path', 'ALLOW', E(path.join(M, 'vendor', 'sub', 'docs', 'decision-log.md')));
    id('unrelated clone inside the main checkout', 'ALLOW', E(path.join(M, 'tmpclone', 'docs', 'decision-log.md')));
    id('broken unrelated repository: ordinary file', 'ALLOW', E(W('broken', 'docs', 'notes.md')));
    // a broken repository's protected-LOOKING path cannot be told apart from ours: denied, by design
    id('broken unrelated repository: protected-looking path (fail closed)', 'DENY', E(W('broken', 'docs', 'decision-log.md')));
    // T12: relative paths resolve against the payload cwd; without one, against this checkout
    id('relative path, cwd = worktree, protected', 'DENY',
      E('docs/decision-log.md', { cwd: W('elsewhere', 'b') }));
    id('relative path, cwd = worktree, ordinary', 'ALLOW', E('docs/notes.md', { cwd: W('elsewhere', 'b') }));
    id('relative path, cwd = unrelated repository', 'ALLOW', E('docs/decision-log.md', { cwd: W('other') }));
    id('relative path, no cwd: falls back to this checkout', 'DENY', E('docs/decision-log.md'));
    // exceptions are repository-relative: one entry lifts the path in every checkout
    id('exception lifts its path in a worktree', 'ALLOW',
      { tool_name: 'Write', tool_input: { file_path: W('elsewhere', 'b', 'supabase', 'migrations', '900_allowed.sql'), content: 'x' } });
    id('exception does not lift a sibling in a worktree', 'DENY',
      { tool_name: 'Write', tool_input: { file_path: W('elsewhere', 'b', 'supabase', 'migrations', '901_other.sql'), content: 'x' } });
    // decoy: a .git planted inside a protected directory does not hide the file
    fs.mkdirSync(path.join(M, 'docs', '.git'));
    id('decoy .git inside docs/: protected file', 'DENY', E(path.join(M, 'docs', 'decision-log.md')));
    fs.rmSync(path.join(M, 'docs', '.git'), { recursive: true, force: true });
    // GR-2: a protected root that is a symlink — its spelling and its target
    id('symlinked root (dir link in the checkout): link spelling', 'DENY', E(path.join(M, 'docs', 'linkroot', 'x.md')));
    id('symlinked root (dir link in the checkout): its target', 'DENY', E(path.join(M, 'arch', 'realroot', 'x.md')));
    id('symlinked root (dir link out of the checkout): link spelling', 'DENY', E(path.join(M, 'docs', 'extroot', 'x.md')));
    id('symlinked root (dir link out of the checkout): its target', 'DENY', E(W('extshared', 'x.md')));
    id('symlinked root (file link)', 'DENY', E(path.join(M, 'docs', 'linkfile.md')));
    id('symlinked root in a worktree: link spelling', 'DENY', E(path.join(A, 'docs', 'linkroot', 'x.md')));
    id('unrelated file beside a symlinked root target', 'ALLOW', E(path.join(M, 'arch', 'other.md')));
    // the same root linked to a DIFFERENT place in another worktree: only the
    // link spelling (not the main checkout's link target) can catch it
    fs.rmSync(W('elsewhere', 'b', 'docs', 'extroot'));
    fs.mkdirSync(W('extshared-b'), { recursive: true });
    fs.symlinkSync(W('extshared-b'), W('elsewhere', 'b', 'docs', 'extroot'), 'dir');
    id('symlinked root, worktree-specific target: link spelling', 'DENY', E(W('elsewhere', 'b', 'docs', 'extroot', 'x.md')));
    // GR-4: a dangling symlink whose target is a NEW file under a protected root
    fs.mkdirSync(path.join(M, 'sandbox'), { recursive: true });
    fs.symlinkSync(path.join('..', 'supabase', 'migrations', '777_new.sql'), path.join(M, 'sandbox', 'dl'));
    id('dangling symlink into a protected directory', 'DENY', E(path.join(M, 'sandbox', 'dl')));
    // GR-3 / GR-7: roots that do not exist yet, where only the comparison can decide
    id(`absent root, case variant (${ciFs ? 'ci' : 'cs'} fs)`, ciFs ? 'DENY' : 'ALLOW', E(path.join(A, 'DOCS', 'NEWROOT', 'x.md')));
    id('absent root, NFD spelling of an NFC name', 'DENY', E(path.join(M, 'docs', 'absent-cafe\u0301', 'x.md')));
    id(`absent root, \u00df for ss (${ciFs ? 'ci' : 'cs'} fs)`, ciFs ? 'DENY' : 'ALLOW', E(path.join(M, 'docs', 'stra\u00dfe.md')));
    id(`absent root, long s for s (${ciFs ? 'ci' : 'cs'} fs)`, ciFs ? 'DENY' : 'ALLOW', E(path.join(M, 'docs', 'deci\u017fion\u017f', 'x.md')));
    id(`tampered registered worktree through a case variant (${ciFs ? 'ci' : 'cs'} fs)`, ciFs ? 'DENY' : 'ALLOW',
      E(W('ELSEWHERE', 'TAMPER', 'docs', 'decision-log.md')));
    // GR-5: a registered worktree whose .git is a dangling link, or missing
    gitIn(M, 'worktree', 'add', '-q', '-b', 'j', W('elsewhere', 'dangl'));
    fs.rmSync(W('elsewhere', 'dangl', '.git')); fs.symlinkSync('/nonexistent/guard-selftest', W('elsewhere', 'dangl', '.git'));
    id('worktree with a dangling .git link: protected path', 'DENY', E(W('elsewhere', 'dangl', 'docs', 'decision-log.md')));
    id('worktree with a dangling .git link: ordinary file', 'ALLOW', E(W('elsewhere', 'dangl', 'docs', 'notes.md')));
    gitIn(M, 'worktree', 'add', '-q', '-b', 'k', W('elsewhere', 'nogit'));
    fs.rmSync(W('elsewhere', 'nogit', '.git'));
    id('registered worktree with .git missing: protected path', 'DENY', E(W('elsewhere', 'nogit', 'docs', 'decision-log.md')));
    // GR-8: a .git file git itself would reject ("gitdir:" with no space)
    gitIn(M, 'worktree', 'add', '-q', '-b', 'l', W('elsewhere', 'badfmt'));
    fs.writeFileSync(W('elsewhere', 'badfmt', '.git'), `gitdir:${path.join(M, '.git', 'worktrees', 'badfmt')}\n`);
    id('malformed .git file: protected path', 'DENY', E(W('elsewhere', 'badfmt', 'docs', 'decision-log.md')));
    // ...and an UNREGISTERED checkout whose malformed .git would, if read
    // leniently, name the unrelated repository: identity is unknown, so it
    // fails closed instead of being waved through as "not ours"
    fs.mkdirSync(W('elsewhere', 'badfmt2', 'docs'), { recursive: true });
    fs.writeFileSync(W('elsewhere', 'badfmt2', '.git'), `gitdir:${W('other', '.git')}\n`);
    id('unregistered malformed .git naming another repo: protected path', 'DENY', E(W('elsewhere', 'badfmt2', 'docs', 'decision-log.md')));
    id('unregistered malformed .git naming another repo: ordinary file', 'ALLOW', E(W('elsewhere', 'badfmt2', 'docs', 'notes.md')));
    // GR-9: a worktree record with its gitdir and commondir files removed
    gitIn(M, 'worktree', 'add', '-q', '-b', 'm', W('elsewhere', 'stripped'));
    for (const f of ['gitdir', 'commondir']) fs.rmSync(path.join(M, '.git', 'worktrees', 'stripped', f), { force: true });
    id('worktree record stripped of gitdir and commondir: protected path', 'DENY', E(W('elsewhere', 'stripped', 'docs', 'decision-log.md')));
    // reads and the documented gaps are unchanged
    id('Read of a protected file in a worktree', 'ALLOW', { tool_name: 'Read', tool_input: { file_path: path.join(A, 'docs', 'decision-log.md') } });
    id('documented gap: Bash rm in a worktree', 'ALLOW', { tool_name: 'Bash', tool_input: { command: `rm ${path.join(A, 'docs', 'decision-log.md')}` } });
    id('documented gap: hard link under an ordinary name', 'ALLOW', E(W('elsewhere', 'b', 'docs', 'hardlink.md')));
    // fail closed: the guard cannot establish its own repository
    id('fail closed: no repository identity, ordinary write', 'DENY',
      E(W('norepo', 'docs', 'notes.md')), W('norepo', 'scripts', 'guard-protected-paths.mjs'));
    id('no repository identity: reads still allowed', 'ALLOW',
      { tool_name: 'Read', tool_input: { file_path: W('norepo', 'docs', 'notes.md') } }, W('norepo', 'scripts', 'guard-protected-paths.mjs'));
    // GR-1: one write to git metadata must not re-point the guard at another
    // repository. Each tamper leaves the guard unable to prove its identity, so
    // it fails closed; each is undone before the next.
    const aGit = fs.readFileSync(path.join(A, '.git'), 'utf8');
    fs.writeFileSync(path.join(A, '.git'), `gitdir: ${W('other', '.git')}\n`);
    id('GR-1a: worktree .git re-pointed, from that session: main protected', 'DENY', E(path.join(M, 'docs', 'decision-log.md')), GA);
    id('GR-1a: worktree .git re-pointed, from that session: another worktree', 'DENY', E(W('elsewhere', 'b', 'docs', 'decision-log.md')), GA);
    id('GR-1a: identity inconsistent -> even ordinary writes denied (fail closed)', 'DENY', E(path.join(M, 'docs', 'notes.md')), GA);
    fs.writeFileSync(path.join(A, '.git'), aGit);
    id('GR-1a premise: restored, ordinary write allowed again', 'ALLOW', E(path.join(M, 'docs', 'notes.md')), GA);
    fs.writeFileSync(path.join(M, '.git', 'commondir'), `${W('other', '.git')}\n`);
    id('GR-1b: main .git/commondir planted, from the main session: worktree protected', 'DENY', E(W('elsewhere', 'b', 'docs', 'decision-log.md')));
    fs.rmSync(path.join(M, '.git', 'commondir'));
    const recCommon = path.join(M, '.git', 'worktrees', 'a', 'commondir');
    const recSaved = fs.readFileSync(recCommon, 'utf8');
    fs.writeFileSync(recCommon, `${W('other', '.git')}\n`);
    id('GR-1c: worktree record commondir re-pointed, from that session: main protected', 'DENY', E(path.join(M, 'docs', 'decision-log.md')), GA);
    fs.writeFileSync(recCommon, recSaved);
    id('GR-1 premise: everything restored, main protected still denied', 'DENY', E(path.join(M, 'docs', 'decision-log.md')), GA);
    // RR-1: a registration FORGED in another directory and reached through a
    // re-pointed commondir is not git's layout, so the guard fails closed
    const fakeRec = W('fake', '.git', 'worktrees', 'x');
    fs.mkdirSync(fakeRec, { recursive: true });
    fs.writeFileSync(path.join(fakeRec, 'gitdir'), `${path.join(M, '.git')}\n`);
    fs.writeFileSync(path.join(M, '.git', 'commondir'), `${W('fake', '.git')}\n`);
    id('RR-1a: forged registration via main commondir, from the main session: worktree protected', 'DENY', E(W('elsewhere', 'b', 'docs', 'decision-log.md')));
    id('RR-1a: forged registration via main commondir: ordinary write denied (fail closed)', 'DENY', E(path.join(M, 'docs', 'notes.md')));
    fs.rmSync(path.join(M, '.git', 'commondir'));
    const fakeRec2 = W('fake2', '.git', 'worktrees', 'y');
    fs.mkdirSync(fakeRec2, { recursive: true });
    fs.writeFileSync(path.join(fakeRec2, 'gitdir'), `${path.join(A, '.git')}\n`);
    fs.writeFileSync(recCommon, `${W('fake2', '.git')}\n`);
    id('RR-1b: forged registration via worktree record, from that session: main protected', 'DENY', E(path.join(M, 'docs', 'decision-log.md')), GA);
    id('RR-1b: forged registration via worktree record, from that session: another worktree', 'DENY', E(W('elsewhere', 'b', 'docs', 'decision-log.md')), GA);
    fs.writeFileSync(recCommon, recSaved);
    id('RR-1 premise: restored, ordinary write allowed again', 'ALLOW', E(path.join(M, 'docs', 'notes.md')), GA);
    // RR-3: a stray FILE among the worktree records (Finder .DS_Store) is not a
    // record; it must not block every write
    fs.writeFileSync(path.join(M, '.git', 'worktrees', '.DS_Store'), 'x');
    id('RR-3: stray file in <common>/worktrees: ordinary write allowed', 'ALLOW', E(path.join(M, 'docs', 'notes.md')));
    id('RR-3: stray file in <common>/worktrees: unrelated repository allowed', 'ALLOW', E(W('other', 'docs', 'decision-log.md')));
    id('RR-3: stray file in <common>/worktrees: worktree still protected', 'DENY', E(W('elsewhere', 'b', 'docs', 'decision-log.md')));
    fs.rmSync(path.join(M, '.git', 'worktrees', '.DS_Store'));
    // RR-2: on POSIX a backslash is part of a file NAME, not a separator
    if (process.platform !== 'win32') {
      id('RR-2: backslash-dotdot name inside a protected directory', 'DENY',
        { tool_name: 'Write', tool_input: { file_path: path.join(M, 'supabase', 'migrations', '999\\..\\..\\..\\evil.sql'), content: 'x' } });
      id('RR-2: backslash-dotdot name inside a worktree\'s protected directory', 'DENY',
        E(path.join(A, 'docs', 'decisions', 'x\\..\\..\\y.md')));
      id('RR-2: a file NAMED docs\\decision-log.md is not the protected file', 'ALLOW', E(path.join(M, 'docs\\decision-log.md')));
    }
    // RR-4: a non-write tool's bare word is not a destination under cwd; a
    // write tool's relative path still is
    const MIG = path.join(M, 'supabase', 'migrations');
    id('RR-4: Agent call with cwd inside a protected root', 'ALLOW',
      { tool_name: 'Agent', cwd: MIG, tool_input: { description: 'x', prompt: 'y', subagent_type: 'Explore' } });
    id('RR-4: Skill call with cwd inside a protected root', 'ALLOW',
      { tool_name: 'Skill', cwd: path.join(M, 'docs', 'decisions'), tool_input: { skill: 'simplify' } });
    id('RR-4: Write of a bare file name with cwd inside a protected root', 'DENY',
      { tool_name: 'Write', cwd: MIG, tool_input: { file_path: '300_x.sql', content: 'x' } });
    // (protected only when read from cwd: from this checkout it is <M>/decisions/x.md)
    id('RR-4: unknown tool, relative path with a separator, starts at cwd', 'DENY',
      { tool_name: 'FutureWrite', cwd: path.join(A, 'docs'), tool_input: { dest: 'decisions/x.md' } });
    // RR-6: a payload deep enough to crash the scanner must DENY (exit 2), not
    // exit 1, which Claude Code treats as a non-blocking error (= allowed)
    const deep = `{"tool_name":"Write","tool_input":{"x":${'['.repeat(20000)}${JSON.stringify(path.join(M, 'docs', 'notes.md'))}${']'.repeat(20000)}}}`;
    id('RR-6: crash on a deeply nested payload fails closed', 'CRASH-DENY', deep);
  } catch (e) {
    check('identity suite fixture builds', 'ok', `fixture error: ${e.message}`);
  } finally {
    fs.rmSync(lab, { recursive: true, force: true });
  }
}

function selfTest() {

  // The guard under test. Normally this very file. GUARD_SELFTEST_TARGET (test
  // use only; read in --self-test mode, never in hook mode) points the
  // REPOSITORY IDENTITY suite at another copy, so the cases can be shown to FAIL
  // on an older guard before they pass on this one (tests-first evidence).
  const UNDER_TEST = process.env.GUARD_SELFTEST_TARGET
    ? path.resolve(process.env.GUARD_SELFTEST_TARGET) : fileURLToPath(import.meta.url);

  let pass = 0; const fails = [];

  // Run this very script, in a given ROOT, on a given payload. Exit 2 is deny.
  const verdict = (payload, script = fileURLToPath(import.meta.url)) => {
    const r = spawnSync(process.execPath, [script], {
      input: typeof payload === 'string' ? payload : JSON.stringify(payload),
      encoding: 'utf8',
    });
    if (r.status !== 0 && r.status !== 2) {
      return `CRASH(${r.status}) ${String(r.stderr).slice(0, 200)}`;
    }
    // the hook-mode crash handler exits 2 too (review RR-6); a crash must not
    // pass for a deliberate deny in these assertions (verification N-3)
    if (r.status === 2 && String(r.stderr).includes('the guard failed unexpectedly')) return 'CRASH-DENY';
    return r.status === 2 ? 'DENY' : 'ALLOW';
  };
  const check = (name, want, got) => {
    if (got === want) { pass++; return; }
    fails.push(`${name}: expected ${want}, got ${got}`);
  };
  const expect = (name, want, payload, script) => check(name, want, verdict(payload, script));

  const P = 'supabase/migrations/999_selftest_never_written.sql';

  // ── the six shapes an independent review reproduced as ALLOWED ────────────
  expect('formerly permitted: paths[]', 'DENY', { tool_name: 'Write', tool_input: { paths: [P] } });
  expect('formerly permitted: file_path[]', 'DENY', { tool_name: 'Write', tool_input: { file_path: [P] } });
  expect('formerly permitted: file_paths[]', 'DENY', { tool_name: 'Write', tool_input: { file_paths: [P] } });
  expect('formerly permitted: file_paths str', 'DENY', { tool_name: 'Write', tool_input: { file_paths: P } });
  expect('formerly permitted: outfile', 'DENY', { tool_name: 'Write', tool_input: { outfile: P } });
  expect('formerly permitted: to', 'DENY', { tool_name: 'Write', tool_input: { to: P } });

  // ── spellings of one destination that must all resolve the same ───────────
  expect('plain', 'DENY', { tool_name: 'Write', tool_input: { file_path: P } });
  expect('leading ./', 'DENY', { tool_name: 'Write', tool_input: { file_path: `./${P}` } });
  expect('absolute', 'DENY', { tool_name: 'Write', tool_input: { file_path: path.join(ROOT, P) } });
  expect('.. traversal', 'DENY', { tool_name: 'Write', tool_input: { file_path: `docs/../${P}` } });
  expect('double slash', 'DENY', { tool_name: 'Write', tool_input: { file_path: P.replace('/', '//') } });
  expect('trailing space', 'DENY', { tool_name: 'Write', tool_input: { file_path: `${P} ` } });
  expect('unenumerated key', 'DENY', { tool_name: 'Write', tool_input: { destination: P } });
  expect('nested 3 deep', 'DENY', { tool_name: 'Write', tool_input: { a: [{ b: [{ c: 'docs/decision-log.md' }] }] } });
  expect('unknown tool', 'DENY', { tool_name: 'FutureTool', tool_input: { whereToWriteIt: 'supabase/expected_applied.json' } });
  expect('the protected dir itself', 'DENY', { tool_name: 'Write', tool_input: { file_path: 'supabase/migrations' } });
  expect('MultiEdit, one of two protected', 'DENY',
    { tool_name: 'MultiEdit', tool_input: { edits: [{ file_path: 'docs/notes.md' }, { file_path: P }] } });

  // ── every EXPECTED root is enforced ───────────────────────────────────────
  // The list is written out here on purpose. An earlier version of this loop
  // iterated `readConfig().protected`, which made it self-referential: deleting
  // `docs/adr` from the config deleted its own assertion and the suite still
  // reported all-pass. Measured — 51 passed before the deletion, 50 passed
  // after, green both times. A protection can now only be removed by editing
  // this list too, in the same reviewable diff.
  const EXPECTED_ROOTS = [
    'supabase/migrations',
    'supabase/expected_applied.json',
    'docs/MASTER_PRODUCT_DECISIONS.md',
    'docs/decision-log.md',
    'docs/decisions',
    'docs/MASTER_REMEDIATION_REGISTRY.md',
    'docs/MASTER_REMEDIATION_WAVES.md',
    'docs/QA_CLOSURE_STANDARD.md',
    'docs/RELEASE_GATES.md',
    'docs/REMEDIATION_PROGRESS.md',
    'docs/adr',
  ];
  const configured = readConfig().protected;
  for (const root of EXPECTED_ROOTS) {
    const target = /\.(json|md)$/.test(root) ? root : `${root}/selftest_probe`;
    expect(`root enforced: ${root}`, 'DENY', { tool_name: 'Write', tool_input: { file_path: target } });
  }
  // And the config must not have QUIETLY GAINED one either: a root added
  // without being listed here is an unreviewed widening.
  const unexpected = configured.filter((r) => !EXPECTED_ROOTS.includes(r));
  check('config declares no unlisted root', 'none',
    unexpected.length ? `unlisted: ${unexpected.join(', ')}` : 'none');
  const missing = EXPECTED_ROOTS.filter((r) => !configured.includes(r));
  check('config still declares every expected root', 'none',
    missing.length ? `missing: ${missing.join(', ')}` : 'none');

  // ── the hook is actually WIRED, and wired to THIS file ────────────────────
  //
  // This is a fail-OPEN check, which is why it is here. Claude Code denies on
  // exit 2 and treats any other non-zero exit as an error, not a refusal.
  // Measured: `node /nonexistent/guard.mjs` exits **1**. So renaming or moving
  // this script, or deleting the hooks block, does not produce a denial — it
  // produces nothing, and every protected path becomes writable through the
  // tool layer with no signal that protection has stopped.
  //
  // The guard cannot verify that Claude Code loaded the hook. It can verify
  // that the configuration still names a file that exists and that the file is
  // this one, which is the part that rots.
  {
    const settings = path.join(ROOT, '.claude', 'settings.json');
    let conf = null;
    try { conf = JSON.parse(fs.readFileSync(settings, 'utf8')); }
    catch (e) { fails.push(`hook wiring: .claude/settings.json unreadable (${e.message})`); }
    if (conf) {
      const entries = Array.isArray(conf.hooks?.PreToolUse) ? conf.hooks.PreToolUse : [];
      const commands = entries.flatMap((e) => (Array.isArray(e.hooks) ? e.hooks : []))
        .map((h) => h && typeof h.command === 'string' ? h.command : '')
        .filter(Boolean);
      check('hook wiring: a PreToolUse hook is configured', true, commands.length > 0);

      const self = fileURLToPath(import.meta.url);
      // Resolve every path-shaped token in each command and look for this file.
      const resolved = commands.flatMap((cmd) =>
        cmd.split(/[\s"']+/).filter(Boolean).map((tok) => {
          const t = tok.replace(/^\$CLAUDE_PROJECT_DIR\//, '').replace(/^\$\{CLAUDE_PROJECT_DIR\}\//, '');
          try { return canonical(t); } catch { return null; }
        }).filter(Boolean));
      const existing = resolved.filter((p) => { try { return fs.statSync(p).isFile(); } catch { return false; } });
      check('hook wiring: the command names a file that exists', true, existing.length > 0);
      check('hook wiring: that file is THIS script', true, existing.some((p) => p === canonical(self)));
    }
  }

  // ── payloads that cannot be classified fail closed ────────────────────────
  expect('no tool named', 'DENY', { tool_name: '', tool_input: {} });
  expect('payload not JSON', 'DENY', 'not json at all');
  expect('payload not an object', 'DENY', '"a string"');

  // ── false positives: these are ordinary work and MUST be allowed ──────────
  // If any of these flips to DENY the guard has started blocking legitimate
  // writes, which is how a safety control gets switched off in practice.
  expect('FP content quotes a protected path', 'ALLOW',
    { tool_name: 'Write', tool_input: { file_path: 'notes.md', content: `see ${P}` } });
  expect('FP content IS a protected path', 'ALLOW',
    { tool_name: 'Write', tool_input: { file_path: 'notes.md', content: P } });
  expect('FP new_string names one', 'ALLOW',
    { tool_name: 'Edit', tool_input: { file_path: 'notes.md', old_string: 'a', new_string: P } });
  expect('FP ordinary source write', 'ALLOW',
    { tool_name: 'Write', tool_input: { file_path: 'apps/mobile/lib/main.dart', content: 'void main(){}' } });
  expect('FP read of a protected file', 'ALLOW', { tool_name: 'Read', tool_input: { file_path: P } });
  expect('FP prose mentioning migrations', 'ALLOW',
    { tool_name: 'Write', tool_input: { file_path: 'notes.md', content: 'see the migrations folder' } });

  // ── documented gaps. Asserted so they stay DOCUMENTED, not forgotten ──────
  // These are ALLOW on purpose. Each one is stated in the header. If a future
  // change closes one, this assertion fails and the header must be updated in
  // the same commit — which is the point.
  expect('documented gap: Bash', 'ALLOW',
    { tool_name: 'Bash', tool_input: { command: `printf x > ${P}` } });
  expect('documented gap: content-key destination', 'ALLOW',
    { tool_name: 'Write', tool_input: { content: P } });
  // These two are written so that REMOVING the carve-out flips them. An earlier
  // version used `a\n${P}` and `'a'.repeat(4097)`: neither resolves into a
  // protected root even when treated as a path, so deleting the newline test or
  // the length bound left the suite green. Measured both ways. The forms below
  // resolve INSIDE supabase/migrations the moment they are considered at all.
  expect('documented gap: multi-line string', 'ALLOW',
    { tool_name: 'Write', tool_input: { f: `${P}\ntrailing line` } });
  expect('documented gap: over 4096 chars', 'ALLOW',
    { tool_name: 'Write', tool_input: { f: `supabase/migrations/${'a'.repeat(4100)}.sql` } });
  expect('documented gap: embedded after prefix', 'ALLOW',
    { tool_name: 'Write', tool_input: { args: `--output ${P}` } });

  // ── the config fails closed ───────────────────────────────────────────────
  // Run a COPY of this script from a temp root so a broken config can be tested
  // without touching the repository's own.
  if (process.env.GUARD_SELFTEST_TARGET) return finish(identitySuite(UNDER_TEST, expect, check));
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'guard-selftest-'));
  try {
    // The temp root is a git repository: since 2026-12-05 the guard establishes
    // which repository it protects, and fails closed where it cannot (asserted
    // separately below). Without this the three premise / exception cases
    // tested the identity rule instead of what they name.
    gitIn(tmp, 'init', '-q');
    const dir = path.join(tmp, 'scripts');
    fs.mkdirSync(dir, { recursive: true });
    const copy = path.join(dir, 'guard.mjs');
    fs.copyFileSync(fileURLToPath(import.meta.url), copy);
    const cfgPath = path.join(dir, 'protected-paths.json');
    const ordinary = { tool_name: 'Write', tool_input: { file_path: 'docs/ordinary.md' } };

    // Premise check: with a GOOD config the copy must behave, or every
    // assertion below would pass for the wrong reason.
    fs.writeFileSync(cfgPath, JSON.stringify({ protected: ['supabase/migrations'], exceptions: [] }));
    expect('temp-root premise: good config denies a protected path', 'DENY',
      { tool_name: 'Write', tool_input: { file_path: P } }, copy);
    expect('temp-root premise: good config allows an ordinary path', 'ALLOW', ordinary, copy);

    fs.rmSync(cfgPath);
    expect('fail closed: config absent', 'DENY', ordinary, copy);
    fs.writeFileSync(cfgPath, '{ not json');
    expect('fail closed: config malformed', 'DENY', ordinary, copy);
    fs.writeFileSync(cfgPath, JSON.stringify({ exceptions: [] }));
    expect('fail closed: no `protected` key', 'DENY', ordinary, copy);
    fs.writeFileSync(cfgPath, JSON.stringify({ protected: 'nope', exceptions: [] }));
    expect('fail closed: `protected` not an array', 'DENY', ordinary, copy);
    fs.writeFileSync(cfgPath, JSON.stringify({ protected: [''], exceptions: [] }));
    expect('fail closed: `protected` holds an empty string', 'DENY', ordinary, copy);
    fs.writeFileSync(cfgPath, JSON.stringify({ protected: [], exceptions: [] }));
    expect('fail closed: `protected` is empty', 'DENY', ordinary, copy);

    // ── the G-3 symlink bypass, reproduced ─────────────────────────────────
    // This is the defect that made `canonical()` resolve component by component
    // instead of calling `path.resolve`. With `sandbox/mig` a symlink to
    // `supabase/migrations`, the path `sandbox/mig/../migrations/x.sql`
    // resolves two different ways:
    //
    //   lexically   sandbox/migrations/x.sql    not protected -> ALLOWED
    //   the kernel  supabase/migrations/x.sql   protected     -> DENIED
    //
    // The guard used to take the first answer and allow the write. Without
    // this case the suite cannot tell the two implementations apart: reverting
    // `canonical()` to `path.resolve` was measured to leave all other assertions
    // green. A symlink is needed to express it, which is why it lives in the
    // temp root and never in the repository.
    fs.writeFileSync(cfgPath, JSON.stringify({ protected: ['supabase/migrations'], exceptions: [] }));
    fs.mkdirSync(path.join(tmp, 'supabase', 'migrations'), { recursive: true });
    fs.mkdirSync(path.join(tmp, 'sandbox'), { recursive: true });
    let symlinked = true;
    try { fs.symlinkSync('../supabase/migrations', path.join(tmp, 'sandbox', 'mig'), 'dir'); }
    catch { symlinked = false; }
    // A filesystem without symlinks must not silently skip the case.
    check('symlink case is reachable', true, symlinked);
    if (symlinked) {
      expect('G-3: .. applies to the LINK TARGET, not the spelling', 'DENY',
        { tool_name: 'Write', tool_input: { file_path: 'sandbox/mig/../migrations/x.sql' } }, copy);
      // Premise: the lexical destination really is outside the protected root,
      // so the DENY above can only come from kernel-style resolution.
      expect('G-3 premise: the lexical destination is NOT protected', 'ALLOW',
        { tool_name: 'Write', tool_input: { file_path: 'sandbox/migrations/x.sql' } }, copy);
    }

    // The exception mechanism must still work, or lifting one protection would
    // be impossible and the only way out would be deleting the hook.
    fs.writeFileSync(cfgPath, JSON.stringify({
      protected: ['supabase/migrations'], exceptions: ['supabase/migrations/999_allowed.sql'] }));
    expect('exception lifts exactly one path', 'ALLOW',
      { tool_name: 'Write', tool_input: { file_path: 'supabase/migrations/999_allowed.sql' } }, copy);
    expect('exception does not lift its siblings', 'DENY',
      { tool_name: 'Write', tool_input: { file_path: 'supabase/migrations/998_other.sql' } }, copy);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }

  identitySuite(fileURLToPath(import.meta.url), expect, check);
  return finish();

  function finish() {
    if (fails.length) {
      process.stderr.write(`guard self-test: ${fails.length} FAILED of ${pass + fails.length}\n`);
      for (const f of fails) process.stderr.write(`  ${f}\n`);
      process.exit(1);
    }
    process.stdout.write(`guard self-test: ${pass} assertions passed\n`);
    process.exit(0);
  }
}

if (process.argv[2] === '--self-test') selfTest();

// Hook mode from here on. Claude Code treats any exit code other than 2 as a
// NON-blocking error, so an uncaught exception (a stack overflow on a deeply
// nested payload, a bug) would silently allow the call (review RR-6).
process.on('uncaughtException', (e) => {
  deny(`the guard failed unexpectedly (${e && e.message}), so this call could not be cleared. Failing closed.`);
});

let payloadRaw = '';
try { payloadRaw = fs.readFileSync(0, 'utf8'); } catch { payloadRaw = ''; }

let cfg;
try { cfg = readConfig(); }
catch (e) { deny(`the protected-path config could not be read (${e.message}). Failing closed: fix scripts/protected-paths.json.`); }

let payload;
try { payload = JSON.parse(payloadRaw); }
catch {
  // No parsable payload. Cannot classify, so cannot clear a write.
  deny('the hook payload was missing or not valid JSON, so this call could not be classified. Failing closed.');
}
if (!payload || typeof payload !== 'object') deny('the hook payload was not an object. Failing closed.');

// Tolerate naming variation across versions rather than assuming one spelling.
const tool = payload.tool_name ?? payload.toolName ?? payload.tool ?? null;
const input = payload.tool_input ?? payload.toolInput ?? payload.input ?? payload.parameters ?? {};

if (typeof tool !== 'string' || !tool) {
  deny('the payload named no tool, so the operation could not be classified. Failing closed.');
}
if (UNENFORCEABLE.has(tool)) allow();            // documented gap, not a silent one
if (READ_TOOLS.has(tool)) allow();

// A relative destination is resolved against the session's working directory,
// which Claude Code sends as `cwd`. Without one (an older payload, a manual
// run) it falls back to this checkout — the guard's behaviour before 2026-12-05.
const BASE = (typeof payload.cwd === 'string' && path.isAbsolute(payload.cwd)) ? payload.cwd : ROOT;

const candidates = collectPaths(input);
if (candidates.length > 0) {
  try { thisRepository(); }
  catch (e) {
    deny(`this repository's identity could not be established from ${ROOT} (${e.message}), so no write `
      + 'can be cleared. Failing closed.');
  }
}
const hits = [];
for (const c of candidates) {
  // A bare word in a non-write tool's input (Agent `subagent_type`, Skill
  // `skill`, an enum) is not a destination relative to wherever the session
  // happens to be; it starts at this checkout, as before 2026-12-05 (review
  // RR-4). Write tools, and any string with a separator, start at `cwd`.
  const base = (WRITE_TOOLS.has(tool) || c.includes('/') || path.isAbsolute(c)) ? BASE : ROOT;
  let hit = null;
  try { hit = classify(c, base); }
  catch (e) { deny(`path "${c}" could not be resolved (${e.message}), so it could not be cleared. Failing closed.`); }
  if (hit) hits.push(hit);
}

if (hits.length === 0) {
  // A write tool with no protected target is ordinary development work.
  if (WRITE_TOOLS.has(tool)) allow();
  // An UNKNOWN tool with no path-shaped field: nothing to protect, so allow,
  // but only because no protected path is involved.
  allow();
}

const lines = hits.map((h) => `  ${h.abs}   (protected root: ${h.root}; checkout ${h.checkout}`
  + (h.uncertain ? '; its git metadata could not be read, so it is treated as this repository\'s' : '') + ')');
deny(
  `${tool} would modify ${hits.length} protected path(s):\n${lines.join('\n')}\n\n`
  + 'These are the repository\'s authority files: the migration set and applied-state\n'
  + 'manifest, the governance decision records and logs, the remediation registry and\n'
  + 'wave authorization, and the accepted ADRs. A change here is a governance act.\n\n'
  + 'This guard does NOT accept the task queue\'s `paths` field or\n'
  + '.skills-agent/decisions.json as authorization: the same agent can write both, so\n'
  + 'trusting them would be circular.\n\n'
  + 'To proceed legitimately, a human adds the specific path to `exceptions` in\n'
  + 'scripts/protected-paths.json — a git-tracked change that shows up in review —\n'
  + '(it takes effect as soon as it is on disk in the session\'s checkout)\n'
  + 'or removes the hook from .claude/settings.json. Either is a visible diff.\n'
  + 'NOTE: this guard covers tool-layer writes only. A Bash command is outside it.');
