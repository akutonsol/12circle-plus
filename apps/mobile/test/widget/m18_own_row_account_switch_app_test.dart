import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/account_app.dart';

// Mission 18 · F1 in the REAL app root (CircleFitnessRoot → AccountScope).
//
// The unit test (test/unit/m18_own_row_account_switch_test.dart) switches the
// member inside ONE provider container. The real app root, AccountScope, gives
// every account its own container: on A → B a new one is made, and the old one
// is disposed after the frame that unmounts its screens. This test measures
// what the app itself reads, with Score or Train open, when the account
// changes: the REAL router, screens, providers, tickers and realtime channels,
// on the fake server and fake socket of support/account_app.dart. MOCKED.
//
// What it pins: each member's own rows are read ONCE per open of the screen;
// the switch lands on /home and reads none of B's; after it nothing of A's is
// read, A's channel (joined while A was on the screen) has left, and B's is
// joined. (Asserted since M18 · T-2; before, only B == A was.)

final _server = AccountServer();
final _realtime = FakeRealtime();

int _reads(String table, String who) =>
    _server.of(table, method: 'GET', by: who).length;

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await initAccountSupabase(_server, _realtime, MemoryStore());
  });

  setUp(() {
    _server.reset();
    setFailureSink((_) {});
    addTearDown(resetFailureSink);
    Map<String, Object?> profile(String id, String first) => {
          'id': id,
          'role': 'client',
          'onboarding_complete': true,
          'first_name': first,
          'last_name': 'L',
          'coaching_mode': 'coach_guided',
          'created_at': '2026-01-02T10:00:00Z',
        };
    _server.rows['user_profiles:$acctA'] = [profile(acctA, 'Alba')];
    _server.rows['user_profiles:$acctB'] = [profile(acctB, 'Bruno')];
    for (final who in [acctA, acctB]) {
      _server.rows['score_events:$who'] = [
        {
          'id': 'ev-$who',
          'user_id': who,
          'action': 'workout_completed',
          'points': 5,
          'created_at': '2026-12-07T08:00:00Z',
        },
      ];
      _server.rows['workout_sessions:$who'] = [
        {
          'id': 'ses-$who',
          'user_id': who,
          'workout_id': 'w-$who',
          'workout_title': 'Upper',
          'status': 'in_progress',
          'started_at': '2026-12-07T08:00:00Z',
          'completed_at': null,
        },
      ];
      _server.rows['workout_set_logs:$who'] = [
        {'session_id': 'ses-$who', 'completed': true, 'user_id': who},
      ];
    }
  });

  for (final (at, table) in [
    ('/score', 'score_events'),
    // Train (/workouts) reads session status only under an assigned
    // program; its switch is covered by the unit test of the same name.
  ]) {
    testWidgets(
        '$at open: switching A → B leaves A\'s rows and channels; '
        'B opening $at reads B\'s $table once', (t) async {
      await mountApp(t, as: acctA, at: at);
      final aOnOpen = _reads(table, acctA);
      // M18 · T-2 (test review): absolute numbers, not only B == A — a cold
      // open that reads twice for both would pass a comparison.
      expect(aOnOpen, 1, reason: 'one open of $at reads $table once');
      expect(_realtime.joinedFor(acctA), isNotEmpty,
          reason: "premise: A's own-row channel was joined while A was on $at "
              '(else "A\'s channels left" below proves nothing)');

      await t.runAsync(() => signInAs(acctB));
      await settleApp(t, 30);
      final landed = appPath(t);
      final bOnSwitch = _reads(table, acctB);
      // The facts behind F1's downgrade (P2 → P4: the shipped switch flow
      // does not reach the double read), asserted, not only printed.
      expect(landed, '/home', reason: 'the switch lands on /home');
      expect(bOnSwitch, 0, reason: "B's $table are not read on the switch");

      appRouter(t).go(at);
      await settleApp(t, 30);
      final bOnOpen = _reads(table, acctB);
      // ignore: avoid_print
      print('M18-F1-APP $at $table: A on open $aOnOpen; after the switch the '
          'app is on $landed and B read $bOnSwitch; B opening $at: '
          '$bOnOpen; A after the switch: ${_reads(table, acctA) - aOnOpen}');
      expect(_reads(table, acctA), aOnOpen,
          reason: 'nothing of A\'s is read after the switch');
      expect(bOnOpen, 1, reason: "B's open of $at reads $table once");
      expect(bOnOpen, aOnOpen,
          reason: 'B\'s open reads what A\'s open read, not twice that');
      expect(_realtime.joinedFor(acctB), isNotEmpty,
          reason: "B's own-row channel is joined once B opens $at");
      expect(_realtime.joinedFor(acctA), isEmpty,
          reason: 'A\'s own-row channels left with A');
      await unmountApp(t, _server);
    });
  }
}
