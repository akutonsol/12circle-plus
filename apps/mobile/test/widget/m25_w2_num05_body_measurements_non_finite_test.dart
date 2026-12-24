import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// Mission 25 · W2 · NUM-05 (item4/REVIEW_I4_NUMERIC.md §1).
//
// Body Progress › Measurements read each `body_measurements.*_cm` value
// `as num` and computed the waist TREND as
// `(last - first) / first * 100`:
//  - a legacy waist of 0 as the first value gave "+Infinity%" (80 after 0)
//    or "NaN%" (0 after 0), and a negative first value a meaningless
//    percentage;
//  - the columns are numeric(5,1): NaN/±Infinity arrive as the strings
//    "NaN"/"Infinity", and the `as num` cast threw while building — the tab,
//    and the Log Measurements sheet's prefill, failed.
//
// Now each value is read once, when the rows are read, through
// `finiteNumberOrNull` (as M24 · M23-NF-04 did for the weigh-ins): a value
// that is not a finite number is read as no value — each site's existing
// missing path ("-- cm", no insight, an empty field; the latest KNOWN value,
// M18 · NP-9) — and recorded once per load with its row
// (`body_measurements.<column> <id>`). TREND shows "--" unless the first
// waist is above 0 — the rule PEAK and LOWEST beside it already use, and the
// sheet's own "above 0 cm" — and the waist-change insight is left out when
// the first waist is not above 0, as when it is missing. No new text.
//
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission25/impl/W2/before/.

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
    });
  });
  tearDown(resetFailureSink);

  /// Newest first, as the screen reads them (`logged_at` descending).
  void measurements(List<Map<String, Object?>> newestFirst) =>
      server.rows['body_measurements'] = {memberA: newestFirst};

  Map<String, Object?> row(String id, Object? waist, int day, {Object? hips}) =>
      {
        'id': id,
        'waist_cm': waist,
        'hips_cm': hips,
        'logged_at': '2026-11-${day.toString().padLeft(2, '0')}T08:00:00Z',
      };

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

  /// What a stat card under [label] shows.
  String stat(WidgetTester t, String label) {
    final card = find.ancestor(
        of: find.text(label),
        matching: find
            .byWidgetPredicate((w) => w.runtimeType.toString() == '_StatCard'));
    expect(card, findsOneWidget, reason: 'premise: the $label card');
    final texts = t
        .widgetList<Text>(
            find.descendant(of: card, matching: find.byType(Text)))
        .map((x) => x.data)
        .toList();
    return texts[1]!; // label, value, unit
  }

  List<String> records() => [for (final f in reported) '${f.error}'];

  void noRawNumbers() {
    expect(find.textContaining('Infinity'), findsNothing);
    expect(find.textContaining('NaN'), findsNothing);
  }

  testWidgets(
      'THE defect: a legacy waist of 0, then 80 — TREND was "+Infinity%"; '
      'it is "--", and the change insight is left out', (t) async {
    measurements([row('m2', 80.0, 14), row('m1', 0, 7)]);
    await openMeasurements(t);
    expect(stat(t, 'PEAK'), '80.0', reason: 'premise');
    expect(stat(t, 'LOWEST'), '--', reason: 'premise: 0 is not shown');
    expect(stat(t, 'TREND'), '--',
        reason: 'THE defect: (80 - 0) / 0 * 100 = +Infinity%');
    noRawNumbers();
    expect(find.textContaining('Waist has changed by'), findsNothing,
        reason: 'not "+80.0 cm since your first measurement" from a 0');
    expect(reported, isEmpty, reason: '0 is a number: nothing to record');
    expect(t.takeException(), isNull);
    await close(t);
  });

  testWidgets('THE defect: 0 then 0 — TREND was "NaN%"; it is "--"', (t) async {
    measurements([row('m2', 0, 14), row('m1', 0, 7)]);
    await openMeasurements(t);
    expect(stat(t, 'TREND'), '--');
    noRawNumbers();
    await close(t);
  });

  testWidgets(
      'THE defect: a negative first waist gave a meaningless percentage; '
      'TREND is "--"', (t) async {
    measurements([row('m2', 80.0, 14), row('m1', -5.0, 7)]);
    await openMeasurements(t);
    expect(stat(t, 'TREND'), '--', reason: 'THE defect: "-1700.0%"');
    await close(t);
  });

  testWidgets('CONTROL: 100 then 80 — TREND -20.0%, the insight as before',
      (t) async {
    measurements([row('m2', 80.0, 14), row('m1', 100.0, 7)]);
    await openMeasurements(t);
    expect(stat(t, 'TREND'), '-20.0%');
    expect(stat(t, 'PEAK'), '100.0');
    expect(stat(t, 'LOWEST'), '80.0');
    expect(
        find.text('Waist reduced by 20.0 cm since your first measurement. '
            'Great progress!'),
        findsOneWidget);
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets(
      'THE defect: the latest waist is "NaN" — the tab threw; it shows '
      '"-- cm" for Waist and records the row', (t) async {
    measurements([row('m1', 'NaN', 14, hips: 95.0)]);
    await openMeasurements(t);
    expect(t.takeException(), isNull,
        reason: 'THE defect: `"NaN" as num` threw while building');
    expect(find.text('95.0 cm'), findsOneWidget, reason: 'Hips as before');
    expect(find.text('-- cm'), findsNWidgets(4),
        reason: 'Waist joins Chest, Arms and Thighs as no value');
    noRawNumbers();
    expect(records(), [
      'Bad state: body_measurements.waist_cm m1 is not a finite number: NaN'
    ]);
    await close(t);
  });

  testWidgets(
      'the latest waist is "Infinity": the latest KNOWN waist stands in, as '
      'for a waist left out (M18 · NP-9)', (t) async {
    measurements([row('m2', 'Infinity', 14), row('m1', 82.0, 7)]);
    await openMeasurements(t);
    expect(t.takeException(), isNull);
    expect(find.text('82.0 cm'), findsWidgets);
    noRawNumbers();
    expect(records(), [
      'Bad state: body_measurements.waist_cm m2 is not a finite number: '
          'Infinity'
    ]);
    await close(t);
  });

  testWidgets(
      'THE defect: "-Infinity" in the history (not the latest) — the chart '
      'and stats threw; that value is left out of them', (t) async {
    measurements([
      row('m3', 80.0, 21),
      row('m2', '-Infinity', 14),
      row('m1', 100.0, 7),
    ]);
    await openMeasurements(t);
    expect(t.takeException(), isNull);
    expect(stat(t, 'TREND'), '-20.0%');
    expect(stat(t, 'LOWEST'), '80.0');
    noRawNumbers();
    expect(records(), [
      'Bad state: body_measurements.waist_cm m2 is not a finite number: '
          '-Infinity'
    ]);
    await close(t);
  });

  testWidgets(
      'THE defect: the Log Measurements sheet prefilled "NaN" with `as num` '
      'and threw; it opens with Waist empty', (t) async {
    measurements([row('m1', 'NaN', 14, hips: 95.0)]);
    await openMeasurements(t);
    t.takeException(); // the tab's own failure is the test above
    final log = find.text('Log Measurement');
    await t.ensureVisible(log.first);
    await t.tap(log.first);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.widgetWithText(TextField, '95.0'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'NaN'), findsNothing);
    await close(t);
  });
}
