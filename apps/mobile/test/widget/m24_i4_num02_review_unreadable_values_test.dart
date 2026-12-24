import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/checkins/presentation/coach_checkin_review_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/owned_writes_postgrest.dart';
import '../support/two_member_postgrest.dart';

// Mission 24 · Item 4 · batch X3 · NUM-02 (REVIEW_I4_NUMERIC): the coach's
// Review Check-In screen opens on a check-in whose numbers are not finite.
//
// A member writes their own `weekly_checkins` row; `overall_score`,
// `sleep_hours` and `energy_level` are `numeric` with no CHECK. PostgREST
// sends a stored NaN / Infinity as the strings "NaN" / "Infinity" (F1), and a
// 1e400 decodes as double.infinity (F2). The screen read `overall_score as
// num?` (TypeError on the string), the shared check-in reader parsed the
// strings into NaN / Infinity, and `build` then threw (`.round()` /
// `.toInt()`) before the Scaffold — no Back, no Next. With nothing selected
// the screen opens the OLDEST submitted check-in, so one such row blocked the
// coach's whole review queue. A NaN sleep printed "Avg Sleep NaN hrs".
//
// Now a value that is not finite is read as missing (recorded), and each one
// is shown the way a missing one already was: no score badge, no Sleep stat
// and no "Avg Sleep" row, no Energy. No wording changed.
//
// Harness: coach_checkin_review_flow_test's (the real screen, the queue and
// selection overridden). MOCKED.
// HOW TO SEE IT FAIL: coach_checkin_review_screen.dart and checkin_columns.dart
// from cplus-run/mission24/impl/I4_X3/before/.

Map<String, dynamic> _checkin(String id, String first,
        [Map<String, dynamic> extra = const {}]) =>
    {
      'id': id,
      'week_number': 14,
      'status': 'submitted',
      'mood': 4,
      'stress_level': 2,
      'user_profiles': {'first_name': first, 'last_name': 'Osei'},
      ...extra,
    };

/// A readable check-in, second in the queue.
final _ok = _checkin('ok', 'Tomas', {
  'overall_score': 7.5,
  'sleep_hours': 7,
  'energy_level': 4,
});

void main() {
  final reported = <String>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(OwnedWritesPostgrest());
    await signInAs(memberA);
  });

  setUp(() {
    reported.clear();
    setFailureSink((f) => reported.add(f.origin));
  });
  tearDown(resetFailureSink);

  /// Opens the screen with nothing selected: it opens the oldest (the first).
  Future<void> open(WidgetTester t, List<Map<String, dynamic>> queue) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    final container = ProviderContainer(overrides: [
      coachSubmittedCheckinsProvider.overrideWith((ref) async => queue),
      currentUserDisplayNameProvider.overrideWithValue('Coach Nadia'),
    ]);
    addTearDown(container.dispose);
    final router = GoRouter(
      initialLocation: '/coach-checkin-review',
      routes: [
        GoRoute(
          path: '/coach-checkin-review',
          builder: (_, __) => const CoachCheckinReviewScreen(),
        ),
      ],
    );
    addTearDown(router.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: router),
    ));
    await t.pumpAndSettle();
  }

  void opensOn(WidgetTester t, String name) {
    expect(t.takeException(), isNull,
        reason: 'THE defect: the screen threw in build');
    expect(find.text('Review Check-In'), findsOneWidget,
        reason: 'THE defect: no Scaffold (no Back, no Next)');
    expect(find.text('$name Osei'), findsOneWidget);
    expect(find.text('Week 14 · 1 of 2'), findsOneWidget,
        reason: 'the queue is read and paged as before');
    expect(find.textContaining('NaN'), findsNothing);
    expect(find.textContaining('Infinity'), findsNothing);
  }

  testWidgets(
      'THE defect: overall_score "NaN" and sleep_hours "Infinity" — the '
      'screen opens; both are shown as missing (no score, no sleep)',
      (t) async {
    await open(t, [
      _checkin('bad', 'Amara', {
        'overall_score': 'NaN',
        'sleep_hours': 'Infinity',
        'energy_level': 3,
      }),
      _ok,
    ]);
    opensOn(t, 'Amara');
    expect(find.text('Avg Sleep'), findsNothing,
        reason: 'missing sleep: no row, as before');
    expect(find.text('Sleep'), findsNothing, reason: 'no Sleep stat');
    expect(find.text('3 of 5'), findsOneWidget, reason: 'energy still read');
    expect(find.text('Mood'), findsOneWidget, reason: 'the summary is there');
    expect(reported.toSet(), {'finiteNumberOrNull'});
  });

  testWidgets('overall_score "NaN" alone: no score badge, the rest as before',
      (t) async {
    await open(t, [
      _checkin('bad', 'Amara', {'overall_score': 'NaN', 'sleep_hours': 6}),
      _ok,
    ]);
    opensOn(t, 'Amara');
    expect(find.text('6.0 hrs'), findsOneWidget, reason: 'control: sleep');
  });

  testWidgets('overall_score 1e400 (decoded as Infinity): no score badge',
      (t) async {
    await open(t, [
      _checkin('bad', 'Amara', {'overall_score': double.infinity}),
      _ok,
    ]);
    opensOn(t, 'Amara');
  });

  testWidgets(
      'sleep_hours "NaN": no "Avg Sleep NaN hrs" — the row is left out, as '
      'for a missing sleep', (t) async {
    await open(t, [
      _checkin('bad', 'Amara', {'sleep_hours': 'NaN'}),
      _ok,
    ]);
    opensOn(t, 'Amara');
    expect(find.text('Avg Sleep'), findsNothing);
  });

  testWidgets('energy_level "NaN": the screen opens, no Energy row', (t) async {
    await open(t, [
      _checkin('bad', 'Amara', {'energy_level': 'NaN'}),
      _ok,
    ]);
    opensOn(t, 'Amara');
    expect(find.text('Energy'), findsNothing);
  });

  testWidgets(
      'control: a readable check-in shows its score, sleep and energy as '
      'before, and nothing is recorded', (t) async {
    await open(t, [
      _ok,
      _checkin('two', 'Amara', {'overall_score': 6}),
    ]);
    expect(t.takeException(), isNull);
    expect(find.text('Tomas Osei'), findsOneWidget);
    expect(find.text('7.5'), findsOneWidget, reason: 'the score badge');
    expect(find.text('7.0 hrs'), findsOneWidget);
    expect(find.text('7 h avg'), findsOneWidget);
    expect(find.text('4 of 5'), findsOneWidget);
    expect(reported, isEmpty);
  });
}
