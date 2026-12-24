import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/checkins/data/weekly_checkin_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · W6 · NUM-X3-R1 (REVIEW_I4_X3 R1, _backlog_add #13): the
// member's own weekly check-in history read `overall_score` `as num?`.
// `weekly_checkins.overall_score` is numeric, and PostgREST sends NaN and
// ±Infinity as the strings "NaN", "Infinity", "-Infinity": one such row threw
// a TypeError and the member's whole history failed to load. It is now read
// as the coach's review screen reads it (M24 · NUM-02): an unreadable score
// is no score (the existing `?? 0`), recorded with the row's id.
//
// MOCKED: support/coach_tools_server.dart (the real auth client, A signed in)
// behind the REAL WeeklyCheckinService.
// HOW TO SEE IT FAIL: weekly_checkin_service.dart from
// cplus-run/mission25/impl/W6/before/ (logs/NUM-X3-R1_before.log).

Map<String, Object?> _row(String id, Object? score, String week) => {
      'id': id,
      'user_id': memberA,
      'week_number': 49,
      'week_start_date': week,
      'status': 'submitted',
      'mood': 4,
      'overall_score': score,
    };

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
    await signInAs(memberA);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  for (final bad in ['NaN', 'Infinity', '-Infinity']) {
    test(
        'THE defect: a history row with overall_score "$bad" — the history '
        'loads; that week has no score; recorded with its id', () async {
      server.tables['weekly_checkins'] = [
        _row('w-good', 7.5, '2026-12-07'),
        _row('w-bad', bad, '2026-11-30'),
      ];
      final history = await WeeklyCheckinService().getWeeklyCheckins();
      expect(history.map((c) => c.id), ['w-good', 'w-bad'],
          reason: 'NUM-X3-R1: one unreadable score failed the whole history');
      expect(history.map((c) => c.overallScore), [7.5, 0]);
      expect(reported, hasLength(1));
      expect('${reported.single.error}',
          contains('weekly_checkins.overall_score w-bad'));
    });
  }

  test(
      'control: numbers, numeric strings and null read as before; nothing '
      'is recorded', () async {
    server.tables['weekly_checkins'] = [
      _row('w1', 8, '2026-12-07'),
      _row('w2', 6.4, '2026-11-30'),
      _row('w3', null, '2026-11-23'),
    ];
    final history = await WeeklyCheckinService().getWeeklyCheckins();
    expect(history.map((c) => c.overallScore), [8, 6.4, 0]);
    expect(reported, isEmpty);
  });
}
