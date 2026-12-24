// SEC-030 … SEC-031 — backend reachability across EVERY caller (Workstream N).
//
// Migration 116 revoked EXECUTE on every function in `public` from PUBLIC, anon
// and authenticated, then granted it back to a named allowlist. That is the
// right shape, and `phase1_security_boundary_test.dart` SEC-024 already guards
// it — but its scan reads `apps/mobile/lib` only:
//
//     "this is the check that stops a new .rpc() call site silently 404ing in
//      production"
//
// The Flutter client is not the only caller. Supabase Edge Functions call RPCs
// too, and one of them calls with the END USER'S JWT rather than the service
// role — so it is subject to exactly the revoke SEC-024 exists to police, and
// SEC-024 cannot see it. The gap is not hypothetical: Workstream D recorded
// E-03, `enrich-exercise` "dead on arrival — migration 116 revoked its RPC",
// and that is precisely this call site.
//
// This guard extends the same reachability check to `supabase/functions`, with
// the caller's ROLE resolved per call so a service-role call (correctly
// unaffected by the revoke) is not reported as broken. The known-unreachable
// set is a SHRINKING allowlist: closing E-03 is a one-line deletion here, and a
// NEW unreachable RPC fails immediately instead of shipping as a dead feature.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Directory _mobileRoot() {
  var dir = Directory.current;
  while (!File('${dir.path}/pubspec.yaml').existsSync()) {
    final parent = dir.parent;
    if (parent.path == dir.path) {
      throw StateError('Could not locate the Flutter package root');
    }
    dir = parent;
  }
  return dir;
}

Directory _repoRoot() {
  var dir = _mobileRoot();
  while (!Directory('${dir.path}/supabase/migrations').existsSync()) {
    final parent = dir.parent;
    if (parent.path == dir.path) {
      throw StateError('Could not locate supabase/migrations');
    }
    dir = parent;
  }
  return dir;
}

String _migration116() {
  final dir = Directory('${_repoRoot().path}/supabase/migrations');
  final f = dir
      .listSync()
      .whereType<File>()
      .firstWhere((f) => f.path.split('/').last.startsWith('116_'));
  return f.readAsStringSync();
}

/// The `authenticated` EXECUTE allowlist declared by migration 116.
Set<String> _allowlist() {
  final block = RegExp(r'allowed constant text\[\] := ARRAY\[(.*?)\];', dotAll: true)
      .firstMatch(_migration116());
  expect(block, isNotNull, reason: 'migration 116 should declare the allowlist');
  return RegExp(r"'([a-z_0-9]+)'")
      .allMatches(block!.group(1)!)
      .map((m) => m.group(1)!)
      .toSet();
}

/// Functions that a FORWARD migration (after 116) grants EXECUTE to
/// `authenticated`, net of any later REVOKE from `authenticated`, applied in
/// migration order. 116's allowlist is not the only source of an `authenticated`
/// grant: e.g. 199 grants `can_write_exercise_media(text)` (the catalog of a
/// 000–244 build confirms has_function_privilege('authenticated', …) = t).
/// Precision, not relaxation: a function is only counted when a GRANT naming it
/// and `authenticated` is literally present and not revoked later.
Set<String> _forwardGrants() {
  final dir = Directory('${_repoRoot().path}/supabase/migrations');
  final files = dir
      .listSync()
      .whereType<File>()
      .where((f) => RegExp(r'^\d{3}_.*\.sql$').hasMatch(f.path.split('/').last))
      .where((f) => int.parse(f.path.split('/').last.substring(0, 3)) > 116)
      .toList()
    ..sort((x, y) => x.path.split('/').last.compareTo(y.path.split('/').last));
  final stmt = RegExp(
      r'\b(GRANT|REVOKE)\s+(?:EXECUTE|ALL(?:\s+PRIVILEGES)?)\s+ON\s+FUNCTION\s+(?:public\.)?([a-z_0-9]+)\s*\([^)]*\)\s+(TO|FROM)\s+([^;]*);',
      caseSensitive: false);
  final granted = <String>{};
  for (final f in files) {
    final sql = f
        .readAsStringSync()
        .split('\n')
        .map((l) => l.split('--').first)
        .join('\n');
    for (final m in stmt.allMatches(sql)) {
      if (!RegExp(r'\bauthenticated\b', caseSensitive: false)
          .hasMatch(m.group(4)!)) {
        continue;
      }
      final verb = m.group(1)!.toUpperCase();
      final dir = m.group(3)!.toUpperCase();
      if (verb == 'GRANT' && dir == 'TO') granted.add(m.group(2)!.toLowerCase());
      if (verb == 'REVOKE' && dir == 'FROM') {
        granted.remove(m.group(2)!.toLowerCase());
      }
    }
  }
  return granted;
}

/// One `.rpc('name')` call site in an Edge Function source file -- `index.ts`
/// or a `.mjs` helper module -- with the client variable it was called on.
/// [function] is the function directory (a shared helper at the top of
/// `supabase/functions`, e.g. `plan_gate.mjs`, is its own name); [file] is the
/// path under `supabase/functions`; [at] is the offset of the call in it.
typedef EdgeCall = ({
  String function,
  String file,
  String client,
  String rpc,
  int at,
});

String _functionsPath() => '${_repoRoot().path}/supabase/functions';

/// A10 (P6 WP3 review A, RR-2): the scan read `*.ts` only, so the six RPC calls
/// in the `.mjs` helper modules -- one of them, `plan_gate.mjs` `client_plan`,
/// on the END USER'S client -- were never checked. A grant later taken from
/// one of them would have left this guard green.
List<File> _edgeSources() {
  final dir = Directory(_functionsPath());
  if (!dir.existsSync()) return const [];
  return dir
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.ts') || f.path.endsWith('.mjs'))
      .where((f) => !f.path.contains('/node_modules/'))
      .toList();
}

String _relative(String path) => path.split('/supabase/functions/').last;

List<EdgeCall> _edgeRpcCalls() {
  final calls = <EdgeCall>[];
  // `db.rpc('x')`, `db?.rpc("x")`, … — a call on anything else (`(db).rpc`,
  // `db.schema('s').rpc`) is not matched, and the A10 test fails on it.
  final callRe = RegExp('(\\w+)\\s*\\??\\.\\s*rpc\\(\\s*[\'"`]([a-z_0-9]+)[\'"`]');
  for (final f in _edgeSources()) {
    final file = _relative(f.path);
    for (final m in callRe.allMatches(f.readAsStringSync())) {
      calls.add((
        function: file.split('/').first,
        file: file,
        client: m.group(1)!,
        rpc: m.group(2)!,
        at: m.start,
      ));
    }
  }
  return calls;
}

enum _Role { service, user }

/// The text between the `(` at [open] and its matching `)`.
String _parenthesised(String src, int open) {
  var depth = 0;
  for (var i = open; i < src.length; i++) {
    if (src[i] == '(') depth++;
    if (src[i] == ')' && --depth == 0) return src.substring(open + 1, i);
  }
  return '';
}

/// The offset just past the body of the function whose parameter list opens at
/// [open]: the `{` after the parameters, to its matching `}`.
int _bodyEnd(String src, int open) {
  final close = open + _parenthesised(src, open).length + 1;
  final brace = src.indexOf('{', close);
  if (brace < 0) return -1;
  var depth = 0;
  for (var i = brace; i < src.length; i++) {
    if (src[i] == '{') depth++;
    if (src[i] == '}' && --depth == 0) return i + 1;
  }
  return src.length;
}

/// Every role the client [variable] can hold at offset [at] of [file] (a path
/// under `supabase/functions`), followed back to the `createClient(...)` that
/// built it:
///  * a parameter of a function the call sits in -> see below; any client of
///    the same name declared in [file] is ADDED, never preferred (a parameter
///    shadows it, and a file can declare the name more than once);
///  * declared in [file] (`const|let|var X = createClient(...)`) -> service if
///    built from the service-role key, user otherwise. A service-role caller is
///    unaffected by migration 116 -- its revokes name PUBLIC, anon and
///    authenticated only, deliberately, so the deterministic engine keeps its
///    execution path;
///  * a parameter must be the FIRST parameter of the innermost function the
///    call sits in that takes it at all (inner functions may close over it)
///    -- positional, or the first key of a destructured `{ ... }` -- and is
///    followed through every call of that function: in [file], and in every
///    file that imports it, each argument resolved the same way.
/// Empty when it cannot be followed (another parameter position, no caller, a
/// caller passing something else): the guard then FAILS, so a new shape is
/// pinned on purpose instead of passing unseen.
Set<_Role> _rolesOf(String file, String variable, int at,
    [Set<String>? seen]) {
  final path = '${_functionsPath()}/$file';
  final src = File(path).readAsStringSync();
  final declared = {
    for (final d in RegExp(
            '(?:const|let|var)\\s+$variable\\s*=\\s*createClient\\(([^;]*?)\\);',
            dotAll: true)
        .allMatches(src))
      d.group(1)!.contains('SERVICE') ? _Role.service : _Role.user,
  };

  // The functions the call sits in, innermost first; the first one that takes
  // [variable] as a parameter is where it comes from (a nested function that
  // does not, e.g. stripe-webhook's `activateRelationship`, closes over it).
  final enclosing = RegExp(r'function\s+(\w+)\s*\(')
      .allMatches(src)
      .where((m) => m.start < at && _bodyEnd(src, m.end - 1) > at)
      .toList()
      .reversed;
  RegExpMatch? fn;
  late String params;
  for (final m in enclosing) {
    params = _parenthesised(src, m.end - 1).trim();
    if (RegExp('\\b$variable\\b').hasMatch(params)) {
      fn = m;
      break;
    }
  }
  if (fn == null) return declared;
  final name = fn.group(1)!;
  final destructured = params.startsWith('{');
  final first =
      RegExp(destructured ? r'^\{\s*(\w+)' : r'^(\w+)').firstMatch(params);
  if (first?.group(1) != variable) return {};

  final key = '$file#$name';
  final visited = {...?seen};
  if (!visited.add(key)) return {};

  // A call of [name] whose first argument has the parameter's shape.
  final callRe = RegExp(destructured
      ? '(?<!function\\s)\\b$name\\s*\\(\\s*\\{\\s*(\\w+)(?:\\s*:\\s*(\\w+))?'
      : '(?<!function\\s)\\b$name\\s*\\(\\s*(\\w+)()');
  final roles = <_Role>{};
  var callers = 0;
  for (final f in _edgeSources()) {
    final other = _relative(f.path);
    final text = f.readAsStringSync();
    if (other != file) {
      // Imported from [file]? Only `import { name } from '<it>'` is followed;
      // any other way of reaching it (an alias, a default or namespace
      // import, a dynamic import, a re-export) cannot be traced: fail.
      bool isIt(String spec) =>
          spec.startsWith('.') &&
          Uri.file(f.path).resolve(spec).toFilePath() == path;
      var imported = false;
      for (final m in RegExp(
              '(import|export)\\s+([^;]*?)\\s*from\\s*([\'"])([^\'"]+)\\3')
          .allMatches(text)) {
        if (!isIt(m.group(4)!)) continue;
        final clause = m.group(2)!.trim();
        if (m.group(1) == 'export' && RegExp('\\b$name\\b').hasMatch(clause)) {
          return {};
        }
        if (!clause.startsWith('{') || !clause.endsWith('}')) return {};
        final names = clause
            .substring(1, clause.length - 1)
            .split(',')
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty);
        if (names.any((s) => s != name && RegExp('^$name\\s+as\\b').hasMatch(s))) {
          return {};
        }
        if (names.contains(name)) imported = true;
      }
      if (RegExp('import\\s*\\(\\s*[\'"`]([^\'"`]+)').allMatches(text)
          .any((m) => isIt(m.group(1)!))) {
        return {};
      }
      if (!imported) continue;
    }
    for (final c in callRe.allMatches(text)) {
      callers++;
      final arg = c.group(2)?.isNotEmpty == true ? c.group(2)! : c.group(1)!;
      final found = _rolesOf(other, arg, c.start, visited);
      if (found.isEmpty) return {};
      roles.addAll(found);
    }
  }
  return callers == 0 ? {} : {...roles, ...declared};
}

Set<_Role> _callRoles(EdgeCall c) => _rolesOf(c.file, c.client, c.at);

String _edgeSource(String functionName) => File(
        '${_repoRoot().path}/supabase/functions/$functionName/index.ts')
    .readAsStringSync();

void main() {
  // ── SEC-030 · the reachability check covers every caller ──────────────────
  group('SEC-030 every RPC an Edge Function calls as the user is reachable', () {
    // Known-unreachable, tracked as Workstream D E-03. `enrich-exercise` calls
    // `seed_exercise` on a client built from the END USER'S Authorization
    // header, so it runs as `authenticated` and migration 116 took its EXECUTE
    // away. The function returns 500 "Failed to save enrichment" for every
    // caller, coach or admin.
    //
    // Remove the entry when the RPC is added to 116's allowlist (or a forward
    // migration grants it), or when the call is moved to the service-role
    // client. Do not add to this list to make a new failure go away.
    const knownUnreachable = {'seed_exercise'};

    test('a forward migration grant counts as reachable (199 can_write_exercise_media)', () {
      // Pins the precision step above: 199's grant is recognised, and the
      // known-unreachable RPC is NOT granted by any forward migration.
      final fwd = _forwardGrants();
      expect(fwd, contains('can_write_exercise_media'));
      expect(fwd.intersection(knownUnreachable), isEmpty);
    });

    test('no Edge Function calls an RPC the caller cannot execute', () {
      final allowed = {..._allowlist(), ..._forwardGrants()};
      final unreachable = <String, Set<String>>{};

      for (final c in _edgeRpcCalls()) {
        final roles = _callRoles(c);
        // Only a call that is service-role on EVERY path is exempt.
        if (roles.length == 1 && roles.single == _Role.service) continue;
        if (allowed.contains(c.rpc)) continue;
        unreachable.putIfAbsent(c.rpc, () => <String>{}).add(c.function);
      }

      printOnFailure(unreachable.entries
          .map((e) => '  ${e.key} <- ${e.value.join(', ')}')
          .join('\n'));

      expect(unreachable.keys.toSet().difference(knownUnreachable), isEmpty,
          reason: 'these RPCs are called from an Edge Function on a user-scoped '
              'client but hold no EXECUTE grant for `authenticated` after '
              'migration 116, so every call fails at runtime. Grant it in a '
              'forward migration or call it on the service-role client — the '
              'Flutter-only scan in SEC-024 cannot see this.');

      expect(knownUnreachable.difference(unreachable.keys.toSet()), isEmpty,
          reason: 'a known-unreachable RPC is now reachable — delete it from '
              '`knownUnreachable` so the guard tightens');
    });

    test('the service-role callers are correctly exempt, and still identified',
        () {
      // If this ever flips to a user-scoped client the exemption above would
      // silently start hiding a real break, so the exemption itself is pinned.
      final serviceRoleCalls = _edgeRpcCalls()
          .where((c) {
            final roles = _callRoles(c);
            return roles.length == 1 && roles.single == _Role.service;
          })
          .map((c) => '${c.function}:${c.rpc}')
          .toSet();
      expect(serviceRoleCalls, {
        'ai-coaching-engine:ai_detect_patterns',
        'ai-coaching-engine:ai_adjust_nutrition',
        // Phase 5 storage (224): the published-copy registry is service-only by
        // design -- bind-exercise-media checks the CALLER with
        // can_write_exercise_media on the user client, then registers as service.
        'bind-exercise-media:exercise_media_object_version',
        'bind-exercise-media:register_exercise_media_copy',
        'enrich-exercise-content:snapshot_exercise_content',
        // Phase 6 (R2-8/R2-9, migration 245): service-only by grant; the
        // webhook and cancel-subscription call them on the service client.
        'cancel-subscription:end_coaching_for_subscription',
        'cancel-subscription:schedule_coaching_end',
        'stripe-webhook:end_coaching_for_subscription',
        'stripe-webhook:schedule_coaching_end',
        'stripe-webhook:record_subscription_review',
        // A10: the `.mjs` helpers, each handed the function's service client
        // (followed from `index.ts` through every call; see `_rolesOf`).
        'ai-coaching-engine:notify_once',
        'create-checkout:event_seats_left',
        'send-checkin-reminder:enqueue_weekly_checkin_reminders',
        'stripe-webhook:activate_paid_relationship',
        'stripe-webhook:record_checkout_outcome',
      });
    });

    test('A10: the .mjs helper modules are scanned, and every client is followed '
        'to the createClient that built it', () {
      final calls = _edgeRpcCalls();
      final mjs = calls
          .where((c) => c.file.endsWith('.mjs'))
          .map((c) => '${c.file}:${c.rpc}')
          .toSet();
      expect(mjs, containsAll(<String>{
        'plan_gate.mjs:client_plan',
        'ai-coaching-engine/persist.mjs:notify_once',
        'create-checkout/event_capacity.mjs:event_seats_left',
        'send-checkin-reminder/reminders.mjs:enqueue_weekly_checkin_reminders',
        'stripe-webhook/activation_gate.mjs:activate_paid_relationship',
        'stripe-webhook/checkout_fulfilment.mjs:record_checkout_outcome',
      }), reason: 'THE gap: the scan read *.ts only');

      // Every `.rpc(` in the sources is one of the calls above: a call this
      // scan cannot attribute to a client variable (`(db).rpc`,
      // `db.schema('s').rpc`, a computed name) would otherwise go unchecked.
      final written = _edgeSources()
          .map((f) => RegExp(r'\.\s*rpc\s*\(').allMatches(f.readAsStringSync()).length)
          .fold<int>(0, (a, b) => a + b);
      expect(calls.length, written,
          reason: 'an rpc call the scan did not parse: name its client plainly');

      final unresolved = calls
          .where((c) => _callRoles(c).isEmpty)
          .map((c) => '${c.file}:${c.client}.rpc(${c.rpc})')
          .toList();
      expect(unresolved, isEmpty,
          reason: 'a client that cannot be followed to its createClient is '
              'neither exempt nor checked -- pin its shape in _rolesOf');

      // The one user-scoped helper: the plan gate calls client_plan as the
      // member (each of its four callers passes `userDb`), so it is checked
      // against the grants above, not exempt.
      final plan = calls.singleWhere((c) => c.file == 'plan_gate.mjs');
      expect(_callRoles(plan), {_Role.user});
    });

    test('the engine path is never revoked from', () {
      // The exemption above is only sound while this holds.
      expect(
          RegExp(r'REVOKE[^;]*FROM[^;]*\bservice_role\b', caseSensitive: false)
              .hasMatch(_migration116()),
          isFalse);
    });
  });

  // ── SEC-031 · the two subject-scoped writers the Edge layer reaches ───────
  //
  // SEC-04 is that seven SECURITY DEFINER functions took a subject uuid as a
  // parameter and never reconciled it with auth.uid(). Migration 116 re-declared
  // five of them behind `can_act_for`. `ai_adjust_nutrition` and
  // `ai_detect_patterns` are the other two, and they are reached from
  // `ai-coaching-engine` as service_role — a path `can_act_for` deliberately
  // permits. What makes that safe is the subject, so the subject is pinned.
  group('SEC-031 the AI engine names its subject from the verified caller', () {
    late final String src = _edgeSource('ai-coaching-engine');

    test('the subject is the token holder, not a request field', () {
      expect(src, contains("createClient(SUPABASE_URL, SUPABASE_ANON_KEY"),
          reason: 'the caller is identified by their own JWT first');
      expect(src, contains('.auth.getUser()'));
      expect(RegExp(r'rpc\(\s*.ai_detect_patterns.,\s*\{\s*p_uid:\s*uid\s*\}')
          .hasMatch(src), isTrue);
      expect(RegExp(r'rpc\(\s*.ai_adjust_nutrition.,\s*\{\s*p_uid:\s*uid\s*\}')
          .hasMatch(src), isTrue);
    });

    test('a subject uuid is never read straight off the request body', () {
      // If a caller could name p_uid, the service-role client would turn
      // SEC-04 back on from outside the database, below every policy.
      expect(RegExp(r'p_uid:\s*(body|payload|req|params)\b').hasMatch(src), isFalse,
          reason: 'p_uid must derive from the verified token, never from input');
    });

    test('can_act_for keeps its service-role arm, which is what this path uses',
        () {
      expect(_migration116(),
          contains('CREATE OR REPLACE FUNCTION public.can_act_for(subject uuid)'));
      expect(_migration116(), contains('(SELECT auth.uid()) IS NULL'));
    });
  });
}
