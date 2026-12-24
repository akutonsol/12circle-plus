import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// M18 · NP-9. Body Progress read every measurement from the newest ROW: a
// member who logged only their waist today (clearing the prefilled hips,
// not measured) was shown "Hips -- cm", lost the waist-to-hip insight, and
// the next Log Measurements sheet opened with Hips empty — although hips
// were logged one row earlier. Each measurement is now its latest known
// value. The real screen over a fake PostgREST (MemberSwitchServer).
//
// HOW TO SEE IT FAIL: restore progress_screen.dart from
// cplus-run/mission18/before_copies/np9/.

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'weight_kg': 80.0, 'weight_goal_kg': 75.0}
        ],
      },
      'weight_logs': {memberA: []},
      // Newest first, as the screen reads them (`logged_at` descending).
      'body_measurements': {
        memberA: [
          {
            'waist_cm': 79.0,
            'hips_cm': null,
            'logged_at': '2026-11-21T08:00:00Z',
          },
          {
            'waist_cm': 80.0,
            'hips_cm': 95.0,
            'logged_at': '2026-11-14T08:00:00Z',
          },
          // An older hips figure: the newest one known (95.0) is shown.
          {
            'waist_cm': 81.0,
            'hips_cm': 97.0,
            'logged_at': '2026-11-07T08:00:00Z',
          },
        ],
      },
    });
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openMeasurements(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 2600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ProgressScreen())));
    await settle(t);
    final tab = find.descendant(
        of: find.byWidgetPredicate((w) =>
            w is Semantics &&
            w.properties.button == true &&
            w.properties.selected != null),
        matching: find.text('Measurements'));
    expect(tab, findsOneWidget, reason: 'premise: the Measurements tab');
    await t.ensureVisible(tab);
    await t.pump();
    await t.tap(tab);
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  testWidgets('a measurement left out of the newest log keeps its last value',
      (t) async {
    await openMeasurements(t);
    expect(find.text('79.0 cm'), findsWidgets,
        reason: 'premise: the newest waist');
    expect(find.text('95.0 cm'), findsOneWidget,
        reason: 'THE defect: "Hips -- cm" although 95.0 was logged');
    expect(find.text('97.0 cm'), findsNothing,
        reason: 'the newest hips known, not the oldest');
    expect(find.textContaining('Waist-to-hip ratio'), findsOneWidget,
        reason: 'THE defect: the insight went with it');
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets('the next Log Measurements sheet starts from those values',
      (t) async {
    await openMeasurements(t);
    final log = find.text('Log Measurement');
    await t.ensureVisible(log.first);
    await t.tap(log.first);
    await t.pumpAndSettle();
    expect(find.widgetWithText(TextField, '95.0'), findsOneWidget,
        reason: 'THE defect: Hips opened empty');
    expect(find.widgetWithText(TextField, '79.0'), findsOneWidget);
    await close(t);
  });

  testWidgets('only a measurement never logged is "-- cm"', (t) async {
    await openMeasurements(t);
    expect(find.text('-- cm'), findsNWidgets(3),
        reason: 'chest, arms and thighs were never logged (the defect made '
            'hips a fourth)');
    await close(t);
  });
}
