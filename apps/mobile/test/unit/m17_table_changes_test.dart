import 'dart:async';

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart'
    as eco;
import 'package:circle_fitness/features/dashboard/domain/dashboard_provider.dart'
    as dash;
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    as coach;
import 'package:circle_fitness/features/home/presentation/home_screen.dart'
    as home;
import 'package:circle_fitness/features/messaging/data/messaging_service.dart';
import 'package:circle_fitness/features/messaging/domain/messaging_provider.dart';
import 'package:circle_fitness/features/scoring/data/score_engine.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart'
    as score;
import 'package:circle_fitness/features/workout/domain/workout_provider.dart'
    as workout;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/quiesce.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · `watchTableChanges`: one way to follow a table, for every reader.
//
// The ticker (tableTickerProvider) starts loading, answers 0, then 1, 2, … per
// change; an own-row ticker is rebuilt for each member and starts again at 0.
//
// - Watched bare, the first 0 rebuilt the reader: every cold open read twice.
// - Mission 16 selected the number instead. That cannot tell a REBUILT ticker's
//   0 from the first one, so it was not used for the messaging readers (a test
//   invalidates that ticker and expects a re-read) or for the own-row tickers
//   (a member's ticker restarting at 0 would compare equal), which kept their
//   double read.
// - `watchTableChanges` listens instead and skips only the answer that replaces
//   a loading state with no value yet. Everything else re-reads.
//
// These tests use tickers of the production shape: a stream whose first event
// is 0; rebuilt (by invalidation, or for a new member on an own-row table) it
// starts again at 0. All MOCKED (fake PostgREST / test doubles), not end-to-end.
//
// HOW TO SEE IT FAIL: the copies before this change are in
// cplus-run/mission17/before_copies/tickers2/ (fail-first log:
// failfirst/m17_tickers_prefix.log), and the helper's mutants in
// failfirst/m17_helper_mutant_*.log.

const _uid = '00000000-0000-4000-8000-0000000f2017';

/// The member an own-row ticker follows (production: currentUserProvider).
final _member = StateProvider<String>((ref) => 'A');

/// Tickers shaped like production.
class _Tickers {
  final _live = <String, StreamController<int>>{};
  final _n = <String, int>{};
  final _all = <StreamController<int>>[];

  Stream<int> build(Ref ref, String table) {
    if (kOwnRowTickers.containsKey(table)) ref.watch(_member);
    final c = StreamController<int>();
    _all.add(c);
    _live[table] = c;
    _n[table] = 0;
    c.add(0); // the initial tick, as realtime.dart
    ref.onDispose(() {
      if (identical(_live[table], c)) _live.remove(table);
    });
    return c.stream;
  }

  void change(String table) => _live[table]!.add(_n[table] = _n[table]! + 1);

  void fail(String table) => _live[table]!.addError(StateError('channel'));

  void close() {
    for (final c in _all) {
      unawaited(c.close());
    }
  }
}

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);
  int requests = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.contains('/rest/v1/')) requests++;
    return super.send(request);
  }
}

int _probeReads = 0;
final _probe = FutureProvider<int>((ref) async {
  watchTableChanges(ref, 'probe_table');
  return ++_probeReads;
});
int _ownProbeReads = 0;
final _ownProbe = FutureProvider<int>((ref) async {
  watchTableChanges(ref, 'workout_set_logs'); // an own-row ticker
  return ++_ownProbeReads;
});

/// Reads the counting fakes made (M18 · T-3): part of what [settle] waits to
/// go quiet, as the tests below assert on them.
int _fakeReads = 0;

class _CountingMessages implements MessagingService {
  int conversations = 0;
  int unread = 0;
  @override
  Future<List<Map<String, dynamic>>> getConversations() async {
    conversations++;
    _fakeReads++;
    return const [];
  }

  @override
  Future<int> getUnreadCount() async {
    unread++;
    _fakeReads++;
    return 3;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CountingEngine implements ScoreEngine {
  int events = 0;
  @override
  Future<List<Map<String, dynamic>>> recentEvents({int limit = 30}) async {
    events++;
    _fakeReads++;
    return const [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Server server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.requests = 0;
    _probeReads = 0;
    _ownProbeReads = 0;
    _fakeReads = 0;
  });

  // Mission 18 · R4-F10: no fixed 60 ms sleep; quiet event-loop turns
  // (test/support/quiesce.dart). The fakes answer with no real delay.
  Future<void> settle() =>
      quiesce(() => server.requests + _probeReads + _ownProbeReads + _fakeReads,
          what: 'reads');

  (ProviderContainer, _Tickers) open({List<Override> more = const []}) {
    final tickers = _Tickers();
    final c = ProviderContainer(overrides: [
      currentUserProvider
          .overrideWithValue(Supabase.instance.client.auth.currentUser),
      tableTickerProvider.overrideWith(tickers.build),
      ...more,
    ]);
    addTearDown(c.dispose);
    addTearDown(tickers.close);
    return (c, tickers);
  }

  group('watchTableChanges', () {
    test('a cold open reads once: not again on the ticker\'s first 0',
        () async {
      final (c, _) = open();
      c.listen(_probe, (_, __) {});
      await settle();
      expect(_probeReads, 1, reason: 'THE defect: the first 0 read again');
    });

    test('every change reads again, once each', () async {
      final (c, t) = open();
      c.listen(_probe, (_, __) {});
      await settle();
      for (var i = 0; i < 3; i++) {
        t.change('probe_table');
        await settle();
      }
      expect(_probeReads, 4);
    });

    test('an invalidated ticker (it starts again at 0) reads again, once',
        () async {
      final (c, _) = open();
      c.listen(_probe, (_, __) {});
      await settle();
      c.invalidate(tableTickerProvider('probe_table'));
      await settle();
      expect(_probeReads, 2,
          reason: 'a refresh forced through the ticker reads exactly once');
    });

    test(
        'an own-row ticker rebuilt for the next member reads again, though '
        'its count is the same 0', () async {
      final (c, t) = open();
      c.listen(_ownProbe, (_, __) {});
      await settle();
      expect(_ownProbeReads, 1, reason: 'THE defect: the first 0 read again');
      c.read(_member.notifier).state = 'B'; // B's ticker: 0 again
      await settle();
      expect(_ownProbeReads, 2,
          reason: "B's ticker answering 0 is not A's 0: it must re-read");
      t.change('workout_set_logs');
      await settle();
      expect(_ownProbeReads, 3, reason: "B's first change re-reads");
    });

    test('a reader opened after the ticker answered reads once', () async {
      final (c, _) = open();
      c.listen(tableTickerProvider('probe_table'), (_, __) {});
      await settle();
      c.listen(_probe, (_, __) {});
      await settle();
      expect(_probeReads, 1);
    });

    test('a first answer that is already a change (not 0) re-reads', () async {
      final ticks = StreamController<int>();
      addTearDown(ticks.close);
      final c = ProviderContainer(overrides: [
        tableTickerProvider.overrideWith((ref, table) => ticks.stream),
      ]);
      addTearDown(c.dispose);
      c.listen(_probe, (_, __) {});
      await settle();
      expect(_probeReads, 1);
      ticks.add(1); // no initial 0 seen: this is a change
      await settle();
      expect(_probeReads, 2,
          reason: 'only the initial 0 is skipped, never a change');
    });

    test('a ticker error re-reads, as watching it did', () async {
      final (c, t) = open();
      c.listen(_probe, (_, __) {});
      await settle();
      t.fail('probe_table');
      await settle();
      expect(_probeReads, 2);
    });
  });

  group('messaging (left bare in Mission 16)', () {
    test(
        'the inbox and the unread count read once on open; a new message '
        'reads both again', () async {
      final svc = _CountingMessages();
      final (c, t) =
          open(more: [messagingServiceProvider.overrideWithValue(svc)]);
      c.listen(conversationsProvider, (_, __) {});
      c.listen(unreadCountProvider, (_, __) {});
      await settle();
      expect((svc.conversations, svc.unread), (1, 1),
          reason: 'THE defect: the tickers\' first 0s read each again');
      expect(c.read(unreadCountProvider).valueOrNull, 3);

      t.change('messages');
      await settle();
      expect((svc.conversations, svc.unread), (2, 2),
          reason: 'CONTROL: a new message still re-reads both');
      t.change('conversations');
      await settle();
      expect((svc.conversations, svc.unread), (3, 2),
          reason: 'a new conversation re-reads the inbox only');
    });
  });

  group('own-row tickers (left bare in Mission 16)', () {
    test('recent score events read once on open; a change reads again',
        () async {
      final engine = _CountingEngine();
      final (c, t) =
          open(more: [score.scoreEngineProvider.overrideWithValue(engine)]);
      c.listen(score.recentScoreEventsProvider, (_, __) {});
      await settle();
      expect(engine.events, 1, reason: 'THE defect: the first 0 read again');
      t.change('score_events');
      await settle();
      expect(engine.events, 2);
    });
  });

  // M17-003: one cold open reads what one change re-reads, for each reader
  // Mission 16 changed without an exact read-count test. Counted as requests
  // to the fake PostgREST, whatever the tables.
  //
  // REGRESSION GUARDS, not fail-first tests (review of M17-003, F4): these
  // readers already read once on a cold open on the base (Mission 16's
  // `.select`), so they pass there too. They pin it now that every reader
  // goes through watchTableChanges.
  group('a cold open reads what one change reads', () {
    final cases = <String, (ProviderListenable<Object?>, List<String>)>{
      'weeklyActivityProvider (coaching_calls)': (
        home.weeklyActivityProvider,
        ['coaching_calls']
      ),
      'myRelationshipProvider (relationships)': (
        eco.myRelationshipProvider,
        ['coach_client_relationships']
      ),
      'pendingRequestsProvider (relationships)': (
        eco.pendingRequestsProvider,
        ['coach_client_relationships']
      ),
      'todayScoreProvider (daily_scores)': (
        eco.todayScoreProvider,
        ['daily_scores']
      ),
      'weekScoresProvider (daily_scores)': (
        eco.weekScoresProvider,
        ['daily_scores']
      ),
      'streakProvider (daily_scores)': (dash.streakProvider, ['daily_scores']),
      'coachAiSignalsProvider (relationships)': (
        coach.coachAiSignalsProvider,
        ['coach_client_relationships']
      ),
      'clientCheckinsProvider (weekly_checkins)': (
        coach.clientCheckinsProvider,
        ['weekly_checkins']
      ),
      'clientWorkoutLogsProvider (workout_sessions)': (
        coach.clientWorkoutLogsProvider,
        ['workout_sessions']
      ),
      'activeSessionProvider (workout_sessions)': (
        workout.activeSessionProvider,
        ['workout_sessions']
      ),
      'programSessionStatusProvider (sessions + own set logs)': (
        workout.programSessionStatusProvider,
        ['workout_sessions', 'workout_set_logs']
      ),
    };
    for (final MapEntry(key: name, value: (reader, tables)) in cases.entries) {
      test(name, () async {
        final (c, t) = open();
        c.listen(reader, (_, __) {});
        await settle();
        final once = server.requests;
        expect(once, greaterThan(0), reason: 'it reads');
        for (final table in tables) {
          final before = server.requests;
          t.change(table);
          await settle();
          expect(server.requests - before, once,
              reason: 'regression guard: a change to $table re-reads, as '
                  'much as an open');
        }
        expect(once, server.requests ~/ (tables.length + 1),
            reason: 'regression guard: the open read twice');
      });
    }
  });
}
