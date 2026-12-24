import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/data/package_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · S2 · M25-X-2 (REVIEW_S1 same-pattern list): `deletePackage`
// sends the DELETE and, when the server refuses it because a client schedule
// still references the package (23503), hides it instead: an UPDATE
// `active=false`, after the DELETE's await. Nothing checked the account in
// between (the coach was not even kept): after A -> B (or a sign-out) while
// the DELETE was out, the UPDATE of A's package went out under the new
// session (P0-FL-59d). RLS left it 0 rows -> PackageNotChanged.
//
// The fix: the coach captured at the start must still be the one signed in
// before the fallback UPDATE; otherwise nothing is sent and a StateError is
// thrown, as this file refuses a write with nobody signed in. Not recorded
// here: both callers (CoachPackagesScreen._delete, and saveSessionTiers ->
// CoachPackagesScreen._save) record what they catch, once.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B;
// every request logged with the account its bearer token names; any request
// held). The 23503 answer is local to this file: it is what PostgREST answers
// for a DELETE a foreign key refuses (409, code 23503). Arrivals are observed
// synchronously (no sleeps).
// HOW TO SEE IT FAIL: package_service.dart from cplus-run/mission25/impl/S2/
// before/ (logs/X-2_before.log).

/// [CoachToolsServer] that also says when a request has ARRIVED, and refuses
/// a DELETE of a package a schedule references, as PostgREST does.
class _Server extends CoachToolsServer {
  final _arrivals = <(bool Function(Sent), Completer<void>)>[];

  /// Package ids a client schedule references.
  final referenced = <String>{};

  Future<void> arrived(bool Function(Sent) match) {
    final c = Completer<void>();
    _arrivals.add((match, c));
    _check();
    return c.future;
  }

  void _check() {
    for (final (match, c) in _arrivals) {
      if (!c.isCompleted && log.any(match)) c.complete();
    }
  }

  @override
  void reset() {
    super.reset();
    _arrivals.clear();
    referenced.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final answer = super.send(request); // logs (and holds) as before
    _check();
    final u = request.url;
    final id = u.queryParameters['id']?.substring(3);
    if (request.method == 'DELETE' &&
        u.path.endsWith('/coach_packages') &&
        referenced.contains(id)) {
      return answer.then((_) => http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({
            'code': '23503',
            'message': 'update or delete on table "coach_packages" violates '
                'foreign key constraint',
          }))),
          409,
          request: request,
          headers: {'content-type': 'application/json'}));
    }
    return answer;
  }
}

bool _delete(Sent s) => s.table == 'coach_packages' && s.method == 'DELETE';

typedef _Tier = ({String name, double price, String description});

void main() {
  final server = _Server();
  final reported = <AppFailure>[];
  late PackageService svc;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    server.tables['coach_packages'] = [
      {'id': 'p4', 'coach_id': memberA, 'sessions': 4, 'type': 'bulk'},
    ];
    server.referenced.add('p4');
    // RLS "coach manages own packages": nobody but A matches A's rows.
    server.zeroRows = (s) => s.who != memberA;
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
    svc = PackageService();
  });
  tearDown(resetFailureSink);

  final accountChanged = isA<StateError>().having(
      (e) => e.message, 'message', contains('the signed-in account changed'));

  Future<Object?> during(Future<Object?> Function() start,
      Future<void> Function() meanwhile) async {
    final hold = server.hold(_delete);
    final out = start();
    await server.arrived(_delete);
    await meanwhile();
    hold.complete();
    try {
      return await out;
    } catch (e) {
      return e;
    }
  }

  List<String> sent() =>
      [for (final s in server.log) '${s.method} ${s.table} ${s.who}'];

  test('control: not referenced -> deleted, as A', () async {
    server.referenced.clear();
    expect(await svc.deletePackage('p4'), PackageRemoval.deleted);
    expect(sent(), ['DELETE coach_packages $memberA']);
  });

  test('control: referenced -> refused (23503), hidden instead, as A',
      () async {
    expect(await svc.deletePackage('p4'), PackageRemoval.hidden);
    expect(sent(), [
      'DELETE coach_packages $memberA',
      'PATCH coach_packages $memberA',
    ]);
    expect(server.log.last.json, {'active': false});
    expect(server.log.last.query, contains('id=eq.p4'));
    expect(reported, isEmpty);
  });

  test('control: a token refresh during the refused DELETE is still A',
      () async {
    expect(await during(() => svc.deletePackage('p4'), refreshSession),
        PackageRemoval.hidden);
    expect(server.writes.every((s) => s.who == memberA), isTrue);
    expect(server.writes, hasLength(2));
  });

  for (final (name, change, who) in [
    ('A -> B', () => signInAs(memberB), memberB),
    ('signed out', signOut, 'anon'),
  ]) {
    group(name, () {
      test(
          'during the refused DELETE: the package is not hidden by anyone '
          'else; refused', () async {
        final e = await during(() => svc.deletePackage('p4'), change);
        expect(server.log.where((s) => s.who != memberA), isEmpty,
            reason: 'X-2: the hide (UPDATE active=false) went out as $who');
        expect(sent(), ['DELETE coach_packages $memberA']);
        expect(e, accountChanged,
            reason: 'never PackageNotChanged from a write sent as $who');
        expect(reported, isEmpty,
            reason: 'the caller records what it catches, once');
      });

      test('through saveSessionTiers (tier 4 removed): the same', () async {
        const Map<int, _Tier> tiers = {
          4: (name: '', price: 0, description: '')
        };
        final e = await during(() => svc.saveSessionTiers(tiers), change);
        expect(server.log.where((s) => s.who != memberA), isEmpty,
            reason: 'X-2: the hide went out as $who');
        expect(sent(), [
          'GET coach_packages $memberA',
          'DELETE coach_packages $memberA',
        ]);
        expect(e, accountChanged, reason: 'nothing was saved: rethrown');
        expect(reported, isEmpty);
      });
    });
  }
}
