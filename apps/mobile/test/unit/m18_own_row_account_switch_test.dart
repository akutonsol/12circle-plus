import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/account_app.dart';
import '../support/quiesce.dart';

// Mission 18 · F1 of the Mission 17 coach/messaging review: an own-row reader
// read the next member's rows TWICE on every account switch.
//
// The production shape, nothing overridden:
// - the readers (recentScoreEventsProvider, programSessionStatusProvider)
//   watch currentUserProvider;
// - their own-row tickers (kOwnRowTickers: score_events, workout_set_logs)
//   follow the member too, through currentUserProvider.select(id);
// - currentUserProvider follows the REAL Supabase auth client
//   (recoverSession of another member's session = an account switch);
// - the tickers open REAL realtime channels on a fake socket that speaks the
//   channel protocol (test/support/account_app.dart).
//
// On a switch the reader rebuilds and reads B's rows (read 1). B's ticker is
// rebuilt as well: loading while still holding A's count, then answering 0.
// Before Mission 18, watchTableChanges took that 0 for a change, because the
// loading state it replaced already had a value, and read again (read 2).
//
// MOCKED: a fake PostgREST and a fake realtime socket, not a live server.
// Fail-first: cplus-run/mission18/failfirst/m18_f1_prefix.log.

final _server = AccountServer();
final _realtime = FakeRealtime();

int _reads(String table, String who) =>
    _server.of(table, method: 'GET', by: who).length;

// R4-F10: no fixed sleep; quiet event-loop turns (test/support/quiesce.dart).
Future<void> _settle() =>
    quiesce(() => _server.sent.length + _realtime.received,
        what: 'requests and channel messages');

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await initAccountSupabase(_server, _realtime, MemoryStore());
  });

  setUp(() async {
    await signOut();
    _server.reset();
    _server.rows['score_events:$acctA'] = [
      {'id': 'ev-a', 'user_id': acctA, 'points': 5},
    ];
    _server.rows['score_events:$acctB'] = [
      {'id': 'ev-b', 'user_id': acctB, 'points': 7},
    ];
    for (final who in [acctA, acctB]) {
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
        {'session_id': 'ses-$who', 'completed': true},
      ];
    }
  });

  /// A container signed in as [who], with [reader] open (as a screen keeps it).
  /// Returns every data answer the reader gave, in order.
  Future<(ProviderContainer, List<Object?>)> open(
      ProviderListenable<AsyncValue<Object?>> reader, String who) async {
    await signInAs(who);
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final seen = <Object?>[];
    c.listen<AsyncValue<Object?>>(reader, (_, next) {
      if (next is AsyncData) seen.add(next.value);
    });
    await _settle();
    return (c, seen);
  }

  group('Score open: recent score events (own-row ticker score_events)', () {
    test('a cold open reads once', () async {
      await open(recentScoreEventsProvider, acctA);
      expect(_reads('score_events', acctA), 1,
          reason: 'regression guard: the ticker\'s first 0 is not a change');
    });

    test('switching to B reads B\'s events ONCE, and never A\'s again',
        () async {
      final (c, seen) = await open(recentScoreEventsProvider, acctA);
      expect(_reads('score_events', acctA), 1, reason: 'premise');
      expect(c.read(currentUserProvider)?.id, acctA, reason: 'premise');

      await signInAs(acctB);
      await _settle();

      expect(c.read(currentUserProvider)?.id, acctB, reason: 'premise');
      expect(_reads('score_events', acctB), 1,
          reason: 'THE defect (F1): B\'s ticker restarting at 0 read B again');
      expect(_reads('score_events', acctA), 1,
          reason: 'nothing of A\'s is read after the switch');
      // Account isolation: what the reader answers now is B's alone.
      expect(c.read(recentScoreEventsProvider).valueOrNull, [
        {'id': 'ev-b', 'user_id': acctB, 'points': 7}
      ]);
      expect(seen.last, c.read(recentScoreEventsProvider).valueOrNull);
      // B's ticker channel follows B; none follows A any more.
      expect(_realtime.joinedFor(acctB), isNotEmpty,
          reason: 'B\'s own-row channel joined');
      expect(_realtime.joinedFor(acctA), isEmpty,
          reason: 'A\'s own-row channel left');
    });

    test('after the switch, a change to B\'s events still reads again, once',
        () async {
      final (c, _) = await open(recentScoreEventsProvider, acctA);
      await signInAs(acctB);
      await _settle();
      final before = _reads('score_events', acctB);

      final sentTo = _realtime.change(
          'score_events', {'id': 'ev-b2', 'user_id': acctB, 'points': 3});
      expect(sentTo, greaterThan(0), reason: 'premise: B\'s channel hears it');
      await _settle();
      expect(_reads('score_events', acctB), before + 1,
          reason: 'a real change after the switch still refreshes');

      // A's change is not B's: B's filtered INSERT binding does not hear it.
      _realtime.change(
          'score_events', {'id': 'ev-a2', 'user_id': acctA, 'points': 1});
      await _settle();
      expect(_reads('score_events', acctB), before + 1,
          reason: 'another member\'s insert is not this member\'s change');
      expect(c.read(currentUserProvider)?.id, acctB);
    });

    test('switching back to A reads A once more, once', () async {
      final (c, _) = await open(recentScoreEventsProvider, acctA);
      await signInAs(acctB);
      await _settle();
      await signInAs(acctA);
      await _settle();
      expect(_reads('score_events', acctA), 2,
          reason: 'one read on open, one on returning: not three');
      expect(_reads('score_events', acctB), 1);
      expect(
          c.read(recentScoreEventsProvider).valueOrNull?.single['id'], 'ev-a');
    });
  });

  group('Train open: program session status (sessions + own set logs)', () {
    test('a cold open reads each table once', () async {
      await open(programSessionStatusProvider, acctA);
      expect((
        _reads('workout_sessions', acctA),
        _reads('workout_set_logs', acctA)
      ), (
        1,
        1
      ));
    });

    test('switching to B reads B\'s sessions and set logs ONCE', () async {
      final (c, _) = await open(programSessionStatusProvider, acctA);
      await signInAs(acctB);
      await _settle();
      expect((
        _reads('workout_sessions', acctB),
        _reads('workout_set_logs', acctB)
      ), (
        1,
        1
      ),
          reason: 'THE defect (F1): B\'s set-log ticker restarting at 0 read '
              'both tables again');
      expect((
        _reads('workout_sessions', acctA),
        _reads('workout_set_logs', acctA)
      ), (
        1,
        1
      ), reason: 'nothing of A\'s is read after the switch');
      final status = c.read(programSessionStatusProvider).valueOrNull!;
      expect(status.keys, contains('w-$acctB'));
      expect(status.keys, isNot(contains('w-$acctA')),
          reason: 'account isolation: A\'s sessions are not B\'s');
      expect(status['w-$acctB']!['logged_sets'], 1);
    });

    test('after the switch, B confirming a set reads again, once', () async {
      await open(programSessionStatusProvider, acctA);
      await signInAs(acctB);
      await _settle();
      final before = _reads('workout_sessions', acctB);
      final sentTo = _realtime.change('workout_set_logs',
          {'id': 'set-2', 'user_id': acctB, 'session_id': 'ses-$acctB'},
          type: 'UPDATE');
      expect(sentTo, greaterThan(0), reason: 'premise: B\'s channel hears it');
      await _settle();
      expect(_reads('workout_sessions', acctB), before + 1,
          reason: 'a real change after the switch still refreshes');
    });
  });

  group('the other ways a ticker restarts still read again', () {
    test('an invalidated own-row ticker (no member change) reads again, once',
        () async {
      final (c, _) = await open(recentScoreEventsProvider, acctA);
      c.invalidate(tableTickerProvider('score_events'));
      await _settle();
      expect(_reads('score_events', acctA), 2,
          reason: 'a refresh forced through the ticker reads exactly once');
    });

    test(
        'a reader rebuilt for another reason while its ticker was answering, '
        'then the ticker restarts: reads again, once', () async {
      final (c, _) = await open(recentScoreEventsProvider, acctA);
      // Pull to refresh on My Score: the reader rebuilds, the ticker does not.
      c.read(scoreRefreshProvider.notifier).state++;
      await _settle();
      expect(_reads('score_events', acctA), 2, reason: 'premise: refreshed');
      // Later the ticker restarts (forced): its 0 is news to this build.
      c.invalidate(tableTickerProvider('score_events'));
      await _settle();
      expect(_reads('score_events', acctA), 3,
          reason: 'a ticker that restarts after the reader built re-reads');
    });

    test(
        'a whole-table reader that does not follow the member still reads on '
        'its own changes after a switch', () async {
      // myScoreProvider follows user_scores (whole-table) and the member.
      final (c, _) = await open(myScoreProvider, acctA);
      await signInAs(acctB);
      await _settle();
      final before = _reads('user_scores', acctB);
      expect(before, 1, reason: 'the switch reads B once');
      _realtime.change('user_scores', {'user_id': acctB, 'total_points': 9},
          type: 'UPDATE');
      await _settle();
      expect(_reads('user_scores', acctB), before + 1);
      expect(c.read(currentUserProvider)?.id, acctB);
    });
  });
}
