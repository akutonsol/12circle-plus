import 'dart:async';

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart'
    as eco;
import 'package:circle_fitness/features/scoring/data/score_engine.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart'
    as score;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 16 · whole-table tickers read once on open, not twice.
//
// tableTickerProvider starts loading and then emits 0 (its "initial tick").
// A reader that watched it bare built on the loading state, read, and was
// rebuilt by the 0, reading everything a second time: every cold open of the
// score card, the leaderboards, the coach's month and leaderboard tabs went to
// the server twice. The roster had the same cause and was fixed in this
// mission; streakProvider is the precedent (`.select(... ?? 0)`).
//
// The tickers here are the production shape: a stream whose first event is 0,
// and a real change is the next number. Each test also checks that a real
// change still re-reads (the reason the ticker is watched at all).
//
// WHAT THIS FILE PINS: 5 of the 16 changed watchers -- myScoreProvider, the
// global and coach leaderboards (score_provider.dart), monthScoresProvider and
// the coach's coachLeaderboardProvider (coach_ecosystem_provider.dart). The
// other 11 are the same one-line change with no read-count test here.
// Readers that also watch an own-row ticker (programSessionStatusProvider:
// workout_set_logs) or the messaging tickers, left bare, still read twice.
//
// Whole-table tickers are never rebuilt in the app (they watch nothing and
// nothing invalidates them), so their count only grows: a change is always a
// new value. The messaging watchers are left bare on purpose (see the mission
// report): a test invalidates that ticker and expects a re-read.
//
// HOW TO SEE IT FAIL: put the bare `ref.watch(tableTickerProvider(...))` back
// in score_provider.dart / coach_ecosystem_provider.dart (the copies in
// cplus-run/mission16/before_copies/tickers/): open reads twice.

const _uid = '00000000-0000-4000-8000-0000000f2016';
const _client = '00000000-0000-4000-8000-00000000a216';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);
  int dailyReads = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method == 'GET' &&
        request.url.path.endsWith('/rest/v1/daily_scores')) {
      dailyReads++;
    }
    return super.send(request);
  }
}

class _CountingEngine implements ScoreEngine {
  int mine = 0;
  int global = 0;
  int coach = 0;

  @override
  Future<Map<String, dynamic>?> myScore() async {
    mine++;
    return null;
  }

  @override
  Future<List<Map<String, dynamic>>> leaderboardGlobal({int limit = 50}) async {
    global++;
    return const [];
  }

  @override
  Future<List<Map<String, dynamic>>> leaderboardCoach(String coachId,
      {int limit = 50}) async {
    coach++;
    return const [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Tickers shaped like production: the first event is 0.
class _Tickers {
  final _byTable = <String, StreamController<int>>{};
  final _count = <String, int>{};

  Stream<int> of(String table) => (_byTable[table] ??= () {
        final c = StreamController<int>();
        c.add(0);
        _count[table] = 0;
        return c;
      }())
          .stream;

  void change(String table) =>
      _byTable[table]!.add(_count[table] = _count[table]! + 1);

  void close() {
    for (final c in _byTable.values) {
      unawaited(c.close());
    }
  }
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
    server.dailyReads = 0;
    server.reads['coach_client_relationships'] = [
      {'client_id': _client}
    ];
  });

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 60));

  ProviderContainer container(_Tickers tickers,
      {List<Override> more = const []}) {
    final c = ProviderContainer(overrides: [
      currentUserProvider
          .overrideWithValue(Supabase.instance.client.auth.currentUser),
      tableTickerProvider.overrideWith((ref, table) => tickers.of(table)),
      ...more,
    ]);
    addTearDown(c.dispose);
    addTearDown(tickers.close);
    return c;
  }

  group('user_scores', () {
    test(
        'the score card and both leaderboards read once on open; a change '
        'reads each again', () async {
      final tickers = _Tickers();
      final engine = _CountingEngine();
      final c = container(tickers,
          more: [score.scoreEngineProvider.overrideWithValue(engine)]);
      c.listen(score.myScoreProvider, (_, __) {});
      c.listen(score.globalLeaderboardProvider, (_, __) {});
      c.listen(score.coachLeaderboardProvider('coach-1'), (_, __) {});
      await settle();

      expect((engine.mine, engine.global, engine.coach), (1, 1, 1),
          reason: 'THE defect: the ticker\'s first 0 read each one again');

      tickers.change('user_scores');
      await settle();
      expect((engine.mine, engine.global, engine.coach), (2, 2, 2),
          reason: 'CONTROL: a score change still re-reads');
    });
  });

  group('daily_scores', () {
    test("the month's scores are read once on open; a change reads again",
        () async {
      final tickers = _Tickers();
      final c = container(tickers);
      c.listen(eco.monthScoresProvider, (_, __) {});
      await settle();
      expect(server.dailyReads, 1,
          reason: 'THE defect: the ticker\'s first 0 read the month again');

      tickers.change('daily_scores');
      await settle();
      expect(server.dailyReads, 2, reason: 'CONTROL: a change still re-reads');
    });

    test("the coach's leaderboard is read once on open; a change reads again",
        () async {
      final tickers = _Tickers();
      final c = container(tickers);
      c.listen(eco.coachLeaderboardProvider, (_, __) {});
      await settle();
      final once = server.dailyReads;
      expect(once, greaterThan(0), reason: 'it reads daily_scores');

      tickers.change('daily_scores');
      await settle();
      final afterChange = server.dailyReads;
      expect(afterChange - once, greaterThan(0),
          reason: 'CONTROL: a change still re-reads');
      expect(once, afterChange - once,
          reason: 'THE defect: opening read as much as two builds');
    });
  });
}
