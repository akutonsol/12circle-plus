import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/data/package_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · S2 · M25-X-1 (REVIEW_S1 same-pattern list):
// `saveSessionTiers` captures the coach (`_requireSignedIn`), reads which
// tiers exist (SELECT, await), then writes the tiers one after another, each
// after the previous write's await: a DELETE (through `deletePackage`), an
// UPDATE by id, an INSERT stamped with the coach. Nothing checked the account
// between them: after A -> B (or a sign-out) the remaining writes went out
// under the new session (P0-FL-59d). RLS ("coach manages own packages", 027)
// leaves B's DELETE/UPDATE 0 rows and refuses B's INSERT; on the server the
// fake models only the 0 rows, so B's INSERT here "succeeds".
//
// The fix: before each tier's write, the coach captured at the start must
// still be the one signed in; otherwise nothing more is sent and a StateError
// is thrown, inside the loop's own try, so the file's established outcome
// holds: nothing saved yet -> that error; some tiers saved ->
// SessionTiersPartlySaved naming them, with the account change as its cause.
// Not recorded here: the one caller (CoachPackagesScreen._save) records what
// it catches, once, as it does `_requireSignedIn`'s refusal.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B;
// every request logged with the account its bearer token names; any request
// held). Arrivals are observed synchronously (no sleeps).
// HOW TO SEE IT FAIL: package_service.dart from cplus-run/mission25/impl/S2/
// before/ (logs/X-1_before.log).

/// [CoachToolsServer] that also says when a request has ARRIVED.
class _Server extends CoachToolsServer {
  final _arrivals = <(bool Function(Sent), Completer<void>)>[];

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
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final answer = super.send(request); // logs before its first await
    _check();
    return answer;
  }
}

bool _read(Sent s) => s.table == 'coach_packages' && s.method == 'GET';
bool _delete(Sent s) => s.table == 'coach_packages' && s.method == 'DELETE';
bool _update(Sent s) => s.table == 'coach_packages' && s.method == 'PATCH';

typedef _Tier = ({String name, double price, String description});

void main() {
  final server = _Server();
  final reported = <AppFailure>[];
  late PackageService svc;
  // 4: offered before, not now -> deleted; 8: offered -> updated;
  // 12: new -> inserted; 16: neither -> nothing.
  const Map<int, _Tier> tiers = {
    4: (name: '', price: 0, description: ''),
    8: (name: 'Eight', price: 100, description: ''),
    12: (name: 'Twelve', price: 150, description: ''),
    16: (name: '', price: 0, description: ''),
  };

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    server.tables['coach_packages'] = [
      {'id': 'p4', 'coach_id': memberA, 'sessions': 4, 'type': 'bulk'},
      {'id': 'p8', 'coach_id': memberA, 'sessions': 8, 'type': 'bulk'},
    ];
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

  Future<Object?> during(
      bool Function(Sent) at, Future<void> Function() meanwhile) async {
    final hold = server.hold(at);
    final out = svc.saveSessionTiers(tiers);
    await server.arrived(at);
    await meanwhile();
    hold.complete();
    try {
      await out;
      return null;
    } catch (e) {
      return e;
    }
  }

  List<String> sent() =>
      [for (final s in server.log) '${s.method} ${s.table} ${s.who}'];

  test('control: as A -> read, delete 4, update 8, insert 12, all as A',
      () async {
    await svc.saveSessionTiers(tiers);
    expect(sent(), [
      'GET coach_packages $memberA',
      'DELETE coach_packages $memberA',
      'PATCH coach_packages $memberA',
      'POST coach_packages $memberA',
    ]);
    expect(server.log.last.json['coach_id'], memberA);
    expect(reported, isEmpty);
  });

  test('control: a token refresh during the read is still A', () async {
    expect(await during(_read, refreshSession), isNull);
    expect(server.writes.every((s) => s.who == memberA), isTrue);
    expect(server.writes, hasLength(3));
  });

  for (final (name, change, who) in [
    ('A -> B', () => signInAs(memberB), memberB),
    ('signed out', signOut, 'anon'),
  ]) {
    group(name, () {
      test('during the read: no tier is written for anyone; refused', () async {
        final e = await during(_read, change);
        expect(server.writes, isEmpty,
            reason: 'X-1: the first tier went out as $who');
        expect(server.log.where((s) => s.who != memberA), isEmpty);
        expect(e, accountChanged,
            reason: 'nothing was saved: the refusal itself');
        expect(reported, isEmpty,
            reason: 'the caller records what it catches, once');
      });

      test(
          'during the first write (tier 4): tiers 8 and 12 are not written '
          'for anyone; partly saved, caused by the account change', () async {
        final e = await during(_delete, change);
        expect(server.log.where((s) => s.who != memberA), isEmpty,
            reason: 'X-1: tier 8 went out as $who');
        expect(sent(), [
          'GET coach_packages $memberA',
          'DELETE coach_packages $memberA',
        ]);
        expect(
            e,
            isA<SessionTiersPartlySaved>()
                .having((p) => p.saved, 'saved', [4]).having(
                    (p) => p.notSaved,
                    'notSaved',
                    [8, 12]).having((p) => p.cause, 'cause', accountChanged));
        expect(reported, isEmpty);
      });

      test(
          'during the second write (tier 8): tier 12 is not inserted for '
          'anyone; partly saved, caused by the account change', () async {
        final e = await during(_update, change);
        expect(server.log.where((s) => s.who != memberA), isEmpty,
            reason: 'X-1: the insert of tier 12 went out as $who');
        expect(
            e,
            isA<SessionTiersPartlySaved>()
                .having((p) => p.saved, 'saved', [4, 8]).having(
                    (p) => p.notSaved,
                    'notSaved',
                    [12]).having((p) => p.cause, 'cause', accountChanged));
        expect(reported, isEmpty);
      });
    });
  }

  test('pinned: a 0-row update as A -> partly saved, PackageNotChanged',
      () async {
    server.zeroRows = (s) => s.who != memberA || _update(s);
    await expectLater(
        svc.saveSessionTiers(tiers),
        throwsA(isA<SessionTiersPartlySaved>()
            .having((p) => p.saved, 'saved', [4]).having(
                (p) => p.cause, 'cause', isA<PackageNotChanged>())));
    expect(server.writes.every((s) => s.who == memberA), isTrue);
  });
}
