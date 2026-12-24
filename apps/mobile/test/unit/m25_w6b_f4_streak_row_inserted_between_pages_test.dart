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

// Mission 25 · W6b · F4 (REVIEW_W6 F4): PS-I4-09's repeat guard failed a
// correct read.
//
// W6 pages both streaks newest first and stops a server that ignores the
// offset by comparing each new page's FIRST date with the previous page's
// LAST. A correct server shifts the next page by one when one row is inserted
// ahead of the read between two pages: today's `daily_scores` row created (or
// its total_score going above 0), or this week's check-in submitted. The next
// page then starts with the day (week) the last one ended with, and the read
// failed: "paged read did not advance", recorded, the day streak an
// AsyncError and the weekly streak null (unknown).
//
// The guard is now readAllRows' "same page again": a page whose first AND last
// dates are the previous page's. A shifted page passes (both streaks count
// through a Set, so the repeated day or week is counted once), and a server
// that ignores the offset is still stopped on its second page.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A), with
// `daily_scores` / `weekly_checkins` answered newest first and paged by
// `offset` / `limit` as PostgREST does (capped at 1000).
// HOW TO SEE IT FAIL: dashboard_provider.dart and weekly_checkin_service.dart
// from cplus-run/mission25/impl/W6b/before/ (logs/F4_before.log).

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

DateTime _today() {
  final now = DateTime.now();
  return DateTime(now.year, now.month, now.day);
}

DateTime _monday() {
  final t = _today();
  return DateTime(t.year, t.month, t.day - (t.weekday - 1));
}

/// [n] consecutive days ending YESTERDAY, newest first (today not scored yet).
List<String> _daysToYesterday(int n) {
  final t = _today();
  return [
    for (var i = 1; i <= n; i++) _ymd(DateTime(t.year, t.month, t.day - i))
  ];
}

/// [n] consecutive weeks ending LAST week (their Mondays), newest first.
List<String> _weeksToLastWeek(int n) {
  final m = _monday();
  return [
    for (var i = 1; i <= n; i++) _ymd(DateTime(m.year, m.month, m.day - 7 * i))
  ];
}

/// [CoachToolsServer], with each listed table's dates answered newest first
/// and paged by `offset` / `limit` (or not, when [ignoresOffset]).
class _Paging extends CoachToolsServer {
  final dates = <String, (String column, List<String> desc)>{};
  bool ignoresOffset = false;

  /// Runs once, right after the first page has been answered: a row written
  /// between the read's first and second requests.
  void Function()? afterFirstPage;

  @override
  void reset() {
    super.reset();
    dates.clear();
    ignoresOffset = false;
    afterFirstPage = null;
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
    // A bound for a reader that asks without end (every await here completes
    // on microtasks, so a test timeout would never fire): past 20 pages of one
    // table the fake answers 500, and the test sees the count.
    if (log.where((s) => s.table == table).length > 20) {
      return http.StreamedResponse(Stream.value(utf8.encode('{}')), 500,
          request: request, headers: {'content-type': 'application/json'});
    }
    final offset =
        ignoresOffset ? 0 : int.parse(u.queryParameters['offset'] ?? '0');
    final limit = int.parse(u.queryParameters['limit'] ?? '1000');
    final (column, desc) = paged;
    final rows = [
      for (final d in desc.skip(offset).take(limit < 1000 ? limit : 1000))
        {column: d, 'total_score': 10}
    ];
    final after = afterFirstPage;
    afterFirstPage = null;
    after?.call();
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

    test(
        "THE defect: today's score lands between the first and second page: "
        'the 120 days read are counted, no failure', () async {
      final days = _daysToYesterday(120);
      server
        ..dates['daily_scores'] = ('score_date', days)
        ..afterFirstPage = () => days.insert(0, _ymd(_today()));
      final read = await streak();
      expect(read.hasError, isFalse,
          reason: 'REVIEW_W6 F4: "paged read did not advance" on a correct '
              'server: ${read.error}');
      expect(read.requireValue, 120,
          reason: 'the second page starts with the day the first ended on, '
              'and that day counts once');
      expect(reads('daily_scores').map((s) => s.who), [memberA, memberA]);
      expect(reported, isEmpty);
    });

    test(
        'control: a server that ignores the offset is still stopped on its '
        'second page, recorded', () async {
      server
        ..dates['daily_scores'] = ('score_date', _daysToYesterday(120))
        ..ignoresOffset = true;
      final read = await streak();
      expect(read.hasError, isTrue);
      expect('${read.error}', contains('paged read did not advance'));
      expect(reads('daily_scores'), hasLength(2));
      expect(reported.map((f) => f.origin), ['streakProvider']);
    });
  });

  group('the weekly check-in streak (getCheckinStreak)', () {
    test(
        "THE defect: this week's check-in lands between the first and second "
        'page: the 70 weeks read are counted, not unknown', () async {
      final weeks = _weeksToLastWeek(70);
      server
        ..dates['weekly_checkins'] = ('week_start_date', weeks)
        ..afterFirstPage = () => weeks.insert(0, _ymd(_monday()));
      expect(await WeeklyCheckinService().getCheckinStreak(), 70,
          reason: 'REVIEW_W6 F4: null ("paged read did not advance") on a '
              'correct server');
      expect(reads('weekly_checkins').map((s) => s.who), [memberA, memberA]);
      expect(reported, isEmpty);
    });

    test(
        'control: a server that ignores the offset is still stopped on its '
        'second page: unknown (null), recorded', () async {
      server
        ..dates['weekly_checkins'] = ('week_start_date', _weeksToLastWeek(70))
        ..ignoresOffset = true;
      expect(await WeeklyCheckinService().getCheckinStreak(), isNull);
      expect(reads('weekly_checkins'), hasLength(2));
      expect(reported.map((f) => f.origin),
          ['WeeklyCheckinService.getCheckinStreak']);
      expect(
          '${reported.single.error}', contains('paged read did not advance'));
    });
  });
}
