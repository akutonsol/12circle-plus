import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/checkins/data/weekly_checkin_service.dart';
import 'package:circle_fitness/features/dashboard/domain/dashboard_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · W6 · PS-I4-09 (REVIEW_I4_PAGINATION_STORAGE §1 I4-09): two
// streaks were counted over one capped read.
//
// * Activity's day streak (`streakProvider`) read the newest 90
//   `daily_scores` days (`limit(90)`): a member on day 120 of a run was told
//   90.
// * The weekly check-in streak (`getCheckinStreak`) read the newest 60 weeks
//   (`limit(60)`): week 70 of a run read 60.
//
// Each now reads newest first, a page of the same size at a time, until the
// run has ended inside what was read (as progress_screen's `_readPhotoStreak`
// does): a run shorter than a page is still ONE read, as before. A server that
// answers a later page with days already read fails the read (it would be
// asked again without end), and the next page is not sent once another
// account is signed in.
//
// NOT changed (OWNER, OD-M19-22 class): a server-side streak.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B)
// with `daily_scores` / `weekly_checkins` answered newest first and paged by
// `offset` / `limit` as PostgREST does (capped at 1000).
// HOW TO SEE IT FAIL: dashboard_provider.dart and weekly_checkin_service.dart
// from cplus-run/mission25/impl/W6/before/ (logs/PS-I4-09_before.log).

/// M25 · FIX6 · M25-FIN-07 / TIA-12(b): the fixtures here and the code under
/// test each take their own `DateTime.now()` (`streakProvider` / `getCheckinStreak` has no clock
/// seam), so a local midnight between the two moves "today" (and, on a
/// Monday, "this week") under one of them: a false failure, never a false
/// pass. A test does not start within [_margin] of a local midnight: it waits
/// until just after it. Nothing is skipped.
const _margin = Duration(seconds: 15);
Future<void> _clearOfMidnight() async {
  final now = DateTime.now();
  final left = DateTime(now.year, now.month, now.day + 1).difference(now);
  if (left < _margin) {
    await Future<void>.delayed(left + const Duration(seconds: 1));
  }
}

String _ymd(DateTime d) => '${d.year.toString().padLeft(4, '0')}-'
    '${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// [n] consecutive days ending today, newest first, then [older] more after a
/// one-day gap.
List<String> _days(int n, {int older = 0}) {
  final now = DateTime.now();
  return [
    for (var i = 0; i < n; i++)
      _ymd(DateTime(now.year, now.month, now.day - i)),
    for (var i = 0; i < older; i++)
      _ymd(DateTime(now.year, now.month, now.day - n - 1 - i)),
  ];
}

/// [n] consecutive weeks ending this week (their Mondays), newest first, then
/// [older] more after a one-week gap.
List<String> _weeks(int n, {int older = 0}) {
  final now = DateTime.now();
  final monday = DateTime(now.year, now.month, now.day - (now.weekday - 1));
  return [
    for (var i = 0; i < n; i++)
      _ymd(DateTime(monday.year, monday.month, monday.day - 7 * i)),
    for (var i = 0; i < older; i++)
      _ymd(DateTime(monday.year, monday.month, monday.day - 7 * (n + 1 + i))),
  ];
}

/// [CoachToolsServer], with each listed table's dates answered newest first
/// and paged by `offset` / `limit` (or not, when [ignoresOffset]).
class _Paging extends CoachToolsServer {
  final dates = <String, (String column, List<String> desc)>{};
  bool ignoresOffset = false;

  /// Runs once, before the first page is answered.
  Future<void> Function()? onFirstPage;

  @override
  void reset() {
    super.reset();
    dates.clear();
    ignoresOffset = false;
    onFirstPage = null;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    final table = u.path.split('/').last;
    final paged = dates[table];
    if (paged == null ||
        request.method != 'GET' ||
        !u.path.startsWith('/rest/')) {
      return super.send(request);
    }
    log.add(Sent(request.method, u.path, Uri.decodeFull(u.query), '',
        TwoMemberPostgrest.who(request)));
    // A bound for the reader that asks without end (every await here
    // completes on microtasks, so a test timeout would never fire): past 20
    // pages of one table the fake answers 500, and the test sees the count.
    if (log.where((s) => s.table == table).length > 20) {
      return http.StreamedResponse(Stream.value(utf8.encode('{}')), 500,
          request: request, headers: {'content-type': 'application/json'});
    }
    final first = onFirstPage;
    onFirstPage = null;
    if (first != null) await first();
    final offset =
        ignoresOffset ? 0 : int.parse(u.queryParameters['offset'] ?? '0');
    final limit = int.parse(u.queryParameters['limit'] ?? '1000');
    final (column, desc) = paged;
    final rows = [
      for (final d in desc.skip(offset).take(limit < 1000 ? limit : 1000))
        {column: d, 'total_score': 10}
    ];
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(rows))), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

void main() {
  final server = _Paging();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
    await _clearOfMidnight();
  });
  tearDown(resetFailureSink);

  Iterable<Sent> reads(String table) =>
      server.log.where((s) => s.table == table);

  group("Activity's day streak (streakProvider)", () {
    Future<AsyncValue<int>> streak() async {
      final c = ProviderContainer(overrides: [
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      ]);
      addTearDown(c.dispose);
      c.listen(streakProvider, (_, __) {});
      // M25 · FIX6 · TIA-06: as long as it takes (within a bound no load
      // reaches), and then checked: an unsettled read made the assertions
      // after it vacuous.
      for (var i = 0; i < 500 && c.read(streakProvider).isLoading; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(c.read(streakProvider).isLoading, isFalse,
          reason: 'premise: the streak was read to the end');
      return c.read(streakProvider);
    }

    test('THE defect: 120 days in a row is a 120-day streak (was 90)',
        () async {
      server.dates['daily_scores'] = ('score_date', _days(120));
      final read = await streak();
      expect(read.requireValue, 120,
          reason: 'PS-I4-09: counted over the newest 90 days only');
      expect(reads('daily_scores').map((s) => s.who), [memberA, memberA]);
      expect(reported, isEmpty);
    });

    test('a run that ends past the first page, at a gap: counted to the gap',
        () async {
      server.dates['daily_scores'] = ('score_date', _days(100, older: 50));
      expect((await streak()).requireValue, 100);
      expect(reads('daily_scores'), hasLength(2));
    });

    test('control: a run shorter than a page is ONE read, as before', () async {
      server.dates['daily_scores'] = ('score_date', _days(30, older: 200));
      expect((await streak()).requireValue, 30);
      expect(reads('daily_scores'), hasLength(1));
      expect(reads('daily_scores').single.query, contains('limit=90'),
          reason: 'the first page is the read it was');
    });

    test('control: no score at all is 0, in one read', () async {
      server.dates['daily_scores'] = ('score_date', []);
      expect((await streak()).requireValue, 0);
      expect(reads('daily_scores'), hasLength(1));
    });

    test(
        'a server that does not honour the offset: the read fails, '
        'recorded, and is not asked again without end', () async {
      server
        ..dates['daily_scores'] = ('score_date', _days(120))
        ..ignoresOffset = true;
      final read = await streak();
      expect(read.hasError, isTrue);
      expect(reads('daily_scores'), hasLength(2));
      expect(reported.map((f) => f.origin), ['streakProvider']);
    });

    test('B signs in while the first page is out: no page is read as B',
        () async {
      // M25 · FIX6 · TIA-05: premises that B signed in while A's first page
      // was out, and that it went out as A (120 days need a second page, as
      // THE defect above shows). Without them this could pass vacuously.
      var fired = false;
      server
        ..dates['daily_scores'] = ('score_date', _days(120))
        ..onFirstPage = () async {
          fired = true;
          await signInAs(memberB);
        };
      await streak();
      expect(fired, isTrue, reason: 'premise: B signed in mid-read');
      expect(reads('daily_scores').first.who, memberA,
          reason: "premise: the first page went out as A");
      expect(reads('daily_scores').first.query, contains(memberA),
          reason: "premise: it asked for A's days");
      // (B's own streak is then read for B, as the provider follows the uid.)
      expect(
          reads('daily_scores')
              .where((s) => s.who == memberB && s.query.contains(memberA)),
          isEmpty,
          reason: "the next page of A's days would go out on B's token");
    });
  });

  group('the weekly check-in streak (getCheckinStreak)', () {
    test('THE defect: 70 weeks in a row is a 70-week streak (was 60)',
        () async {
      server.dates['weekly_checkins'] = ('week_start_date', _weeks(70));
      expect(await WeeklyCheckinService().getCheckinStreak(), 70,
          reason: 'PS-I4-09: counted over the newest 60 weeks only');
      expect(reads('weekly_checkins').map((s) => s.who), [memberA, memberA]);
      expect(reported, isEmpty);
    });

    test('a run that ends past the first page, at a gap: counted to the gap',
        () async {
      server.dates['weekly_checkins'] =
          ('week_start_date', _weeks(65, older: 40));
      expect(await WeeklyCheckinService().getCheckinStreak(), 65);
      expect(reads('weekly_checkins'), hasLength(2));
    });

    test('control: a run shorter than a page is ONE read, as before', () async {
      server.dates['weekly_checkins'] =
          ('week_start_date', _weeks(12, older: 100));
      expect(await WeeklyCheckinService().getCheckinStreak(), 12);
      expect(reads('weekly_checkins'), hasLength(1));
      expect(reads('weekly_checkins').single.query, contains('limit=60'),
          reason: 'the first page is the read it was');
    });

    test(
        'a server that does not honour the offset: unknown (null), '
        'recorded, not asked again without end', () async {
      server
        ..dates['weekly_checkins'] = ('week_start_date', _weeks(70))
        ..ignoresOffset = true;
      expect(await WeeklyCheckinService().getCheckinStreak(), isNull);
      expect(reads('weekly_checkins'), hasLength(2));
      expect(reported.map((f) => f.origin),
          ['WeeklyCheckinService.getCheckinStreak']);
    });

    test('B signs in while the first page is out: no page is read as B',
        () async {
      // M25 · FIX6 · TIA-05: premises, as for the day streak above.
      var fired = false;
      server
        ..dates['weekly_checkins'] = ('week_start_date', _weeks(70))
        ..onFirstPage = () async {
          fired = true;
          await signInAs(memberB);
        };
      await WeeklyCheckinService().getCheckinStreak();
      expect(fired, isTrue, reason: 'premise: B signed in mid-read');
      expect(reads('weekly_checkins').first.who, memberA,
          reason: "premise: the first page went out as A");
      expect(reads('weekly_checkins').first.query, contains(memberA),
          reason: "premise: it asked for A's weeks");
      expect(
          reads('weekly_checkins')
              .where((s) => s.who == memberB && s.query.contains(memberA)),
          isEmpty,
          reason: "the next page of A's weeks would go out on B's token");
    });
  });
}
