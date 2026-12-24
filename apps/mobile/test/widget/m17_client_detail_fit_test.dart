import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/package_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';
import '../support/two_member_postgrest.dart'
    show TwoMemberPostgrest, initTwoMemberSupabase, memberA, signInAs;

// Mission 17 · UX-38 · a client's page, for their coach, at large text.
//
// Found by fit-matrix sweeps (cplus-run/mission17/b5fit/probe_prefix.log, which
// could not load a client, and probe_client_detail.log, with one):
//  * The header: Back and the client's name in a Row that could not wrap
//    (client_detail_screen.dart:297) — on every tab, at every size, for a
//    long name.
//  * PAR-Q: "RISK LEVEL" and its pill (:1216), "INJURIES & LIMITATIONS" and
//    "ACTIVE" (:1292), beside a Spacer — from 1x on 320–390 dp in the test
//    font, 1.3x everywhere.
//  * Progress: the three section titles beside their icons (:1405, :1454,
//    :1510); a session's name, minutes and day (:1433); a weight and its day
//    (:1493); a check-in's day and its mood / energy / stress (:1556); a label
//    and its value (:1663, the nutrition notes) — from 1x on every phone.
// The name wraps; a heading's pill, a row's value and a row's figures go under
// it when the two do not fit (at the right, as before, when they do); a title
// wraps beside its icon. Nothing is shrunk.
//
// Harness: a signed-in coach (a fake session over a fake server on an
// unroutable URL); the client's page, the intake assessment, the paid-plan
// check, the schedule, the score and the coach's programs overridden — a
// client with two sessions, three weights, two check-ins and a nutrition plan.
// MOCKED.
// HOW TO SEE IT FAIL: client_detail_screen.dart from
// cplus-run/mission17/before_copies/ux38/ (failfirst/m17_ux38_prefix.log).

const _client = 'ux38-client';
const _name = 'Maximiliana Featherstonehaugh-Okonkwo';

String _ago(int days) =>
    DateTime.now().subtract(Duration(days: days)).toUtc().toIso8601String();

Map<String, dynamic> _intake() => {
      'has_assessment': true,
      'risk_level': 'moderate',
      'risk_score': 3,
      'risk_flags': ['High blood pressure', 'Previous lower-back injury'],
      'medical_conditions': ['Hypertension', 'Seasonal asthma'],
      'has_injuries': true,
      'injury_locations': ['Lower back', 'Left knee'],
      'injury_description': 'Herniated disc in 2019, managed with '
          'physiotherapy; left knee meniscus tear in 2021.',
      'parq_answers': {
        'heart_condition': false,
        'chest_pain': false,
        'dizziness': true,
        'bone_joint': true,
        'medication': true,
        'other_reason': false,
      },
      'fitness_goal': 'build_muscle',
      'nutrition_goal': 'maintain',
      'target_timeline': '6 months',
      'sleep_hours': '6-7',
      'stress_level': 7,
      'occupation': 'Paediatric intensive-care nurse (rotating night shifts)',
      'experience_level': 'intermediate',
      'worked_with_coach_before': true,
      'training_days_per_week': 4,
      'training_location': 'mixed',
      'dietary_restrictions': 'Vegetarian, no shellfish',
      'food_allergies': 'Peanuts, tree nuts',
    };

Map<String, dynamic> _page() => {
      'id': _client,
      'first_name': 'Maximiliana',
      'last_name': 'Featherstonehaugh-Okonkwo',
      'role': 'client',
      'gender': 'female',
      'date_of_birth': '1990-04-12',
      'height_cm': 172,
      'weight_kg': 68.4,
      'weight_goal_kg': 64,
      'fitness_goal': 'build_muscle',
      'coaching_mode': 'hybrid',
      'onboarding_complete': true,
      'created_at': _ago(60),
      'today_score': {
        'total_score': 78,
        'workout_points': 30,
        'nutrition_points': 20,
        'habits_points': 18,
        'checkin_points': 10,
      },
      'habits': [
        {'name': 'Drink 3 litres of water', 'emoji': '💧'},
        {'name': '10,000 steps before dinner', 'emoji': '🚶'},
      ],
      'program_assignment': {
        'start_date': _ago(28),
        'created_at': _ago(28),
        'workout_programs': {
          'name': 'Hypertrophy Block: Upper / Lower Split',
          'duration_weeks': 8
        },
      },
      'weekly_checkins': [
        {
          'week_start_date': _ago(7).substring(0, 10),
          'submitted_at': _ago(6),
          'mood': 4,
          'stress_level': 6,
        },
        {
          'week_start_date': _ago(14).substring(0, 10),
          'submitted_at': _ago(13),
          'mood': 3,
          'stress_level': 7,
        },
      ],
      'weight_logs': [
        {'weight_kg': 68.4, 'logged_at': _ago(1)},
        {'weight_kg': 69.1, 'logged_at': _ago(8)},
        {'weight_kg': 70.2, 'logged_at': _ago(15)},
      ],
      'workout_logs': [
        {
          'completed_at': _ago(1),
          'workout_title': 'Upper Body Hypertrophy — Push Emphasis',
          'duration_seconds': 3900
        },
        {
          'completed_at': _ago(3),
          'workout_title': 'Lower Body Strength — Posterior Chain',
          'duration_seconds': 4200
        },
      ],
      'progress_photos': const [],
      'nutrition_plan': {
        'calories_target': 2150,
        'protein_g': 140,
        'carbs_g': 230,
        'fat_g': 70,
        'notes': 'Front-load carbohydrates around training sessions.',
      },
      'whole_history': {
        'weekly_checkins': true,
        'weight_logs': true,
        'workout_logs': true
      },
    };

Future<void> _open(WidgetTester t, int tab,
    {Map<String, dynamic> Function() page = _page}) async {
  await t.pumpWidget(ProviderScope(
    overrides: [
      clientDetailProvider(_client).overrideWith((ref) async => page()),
      clientAssessmentProvider(_client).overrideWith((ref) async =>
          ClientAssessment(ClientAssessmentStatus.loaded, _intake())),
      clientHasPaidPlanProvider(_client).overrideWith((ref) async => true),
      clientScheduleProvider(_client).overrideWith((ref) async => null),
      clientScoreProvider(_client).overrideWith((ref) async => null),
      myProgramsProvider
          .overrideWith((ref) async => const <Map<String, dynamic>>[]),
    ],
    child: MaterialApp(
      home: ClientDetailScreen(
          clientId: _client,
          clientName: _name,
          owner: memberA,
          initialTab: tab),
    ),
  ));
  for (var i = 0; i < 8; i++) {
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await t.pump(const Duration(milliseconds: 250));
  }
}

/// [expectTextNotShrunk], with one exception named: the score ring's readout
/// sits in a FittedBox (P0-FL-48's fix, pinned by
/// coach_reads_assessment_through_logged_route_test: the readout stays inside
/// the ring at 2x; its box grows with the text to 112 dp, and past that the
/// readout is scaled down as a last resort). Up to 2x it must not scale the
/// readout at all. At 3x it does, a little, in the test font (109 x 116 in
/// 105 x 112: about 4%): that is P0-FL-48's recorded choice, not changed here
/// (OD-M17-17 item 30 asks about it), and is held to at most 10%. Every other
/// FittedBox fails.
void _expectNotShrunk(WidgetTester t, double scale) {
  final app = find.byType(MaterialApp);
  for (final e in find
      .descendant(of: app, matching: find.byType(FittedBox))
      .evaluate()) {
    expect(
        find.descendant(
            of: find.byElementPredicate((x) => x == e),
            matching: find.text('/100')),
        findsOneWidget,
        reason: 'text must wrap or grow, never be scaled down: the only '
            'FittedBox allowed is the score ring\'s readout');
    final box = e.renderObject! as RenderProxyBox;
    final content = box.child!.size;
    final fit = [
      box.size.width / content.width,
      box.size.height / content.height,
      1.0
    ].reduce((a, b) => a < b ? a : b);
    expect(fit, scale >= 3 ? greaterThanOrEqualTo(0.9) : 1.0,
        reason: 'the score ring scaled its readout down: $content in '
            '${box.size}');
  }
  var checked = 0;
  for (final e
      in find.descendant(of: app, matching: find.byType(RichText)).evaluate()) {
    final p = e.renderObject! as RenderParagraph;
    if ((p.text.style?.fontFamily ?? '').contains('Icons')) continue;
    // As expectTextNotShrunk: text in an AppBar or an avatar is exempt.
    var exempt = false;
    e.visitAncestorElements((a) {
      if (a.widget is AppBar || a.widget is CircleAvatar) exempt = true;
      return !exempt;
    });
    if (exempt) continue;
    expect(p.textScaler.scale(10), closeTo(10 * scale, 0.01),
        reason: '"${p.text.toPlainText()}" was shrunk');
    checked++;
  }
  expect(checked, greaterThan(0), reason: 'premise: some text was measured');
}

/// M17 · UX-58: [expectNoTextClipped], measured at the width each text was
/// laid out to. The shared check measures at the text's own width plus half a
/// point: here, at 2x on 390 dp, "→ Stable" is wider than its trend chip, so
/// the word is broken by letters, and at 131.5 dp it breaks into three lines
/// where at its 131 dp it took two — a cut reported where nothing was cut (its
/// height was not limited; ux58 probe). Every other rule is the shared one;
/// the tab labels are exempt, as on Challenges: Flutter fixes a tab's height.
void _expectNoTextClipped(WidgetTester t) {
  final cut = <String>[];
  var measured = 0;
  for (final e in find
      .descendant(of: find.byType(MaterialApp), matching: find.byType(RichText))
      .evaluate()) {
    final p = e.renderObject! as RenderParagraph;
    if (!p.hasSize || p.size.isEmpty) continue;
    if ((p.text.style?.fontFamily ?? '').contains('Icons')) continue;
    var exempt = false;
    e.visitAncestorElements((a) {
      if (a.widget is AppBar || a.widget is TabBar) exempt = true;
      return !exempt;
    });
    if (exempt) continue;
    measured++;
    final width = p.constraints.hasBoundedWidth
        ? p.constraints.maxWidth
        : p.size.width + 0.5;
    final need = p.getMaxIntrinsicHeight(width);
    if (need - p.size.height > 0.5) {
      cut.add('"${p.text.toPlainText()}" ${p.size.height.toStringAsFixed(1)} '
          'of ${need.toStringAsFixed(1)}');
    }
  }
  expect(measured, greaterThan(0), reason: 'premise: some text was measured');
  expect(cut, isEmpty, reason: 'text cut off by a fixed-size box');
}

Future<void> _close(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  await t.pump(const Duration(seconds: 5));
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(TwoMemberPostgrest());
    await signInAs(memberA);
  });

  // Each tab, a text that says it is drawn with the client's data, and how
  // many phone-heights tall the window is. The tabs are lazy lists: the
  // Progress tab's premise is in the last card checked, so at 3x its window is
  // tall enough for every card above it to be built.
  const tabs = <int, (String, String, int)>{
    0: ('Overview', '172cm', 6),
    1: ('Assessment', 'Primary Goal', 6),
    2: ('PAR-Q', 'INJURIES & LIMITATIONS', 6),
    3: ('Progress', 'RECENT CHECK-INS', 16),
  };

  for (final MapEntry(key: tab, value: (name, premise, tall)) in tabs.entries) {
    group(name, () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk', (t) async {
            final seen = recordOverflows();
            fitWindow(t, w, h * tall, s);
            await _open(t, tab);
            expect(t.takeException(), isNull);
            expect(find.text(premise), findsWidgets, reason: 'premise');
            expect(overflowsIn(t, seen, find.byType(MaterialApp)), isEmpty,
                reason: 'THE defect: a row overflowed');
            _expectNotShrunk(t, s);
            // M17 · UX-58: and no text cut off by a fixed-size box.
            _expectNoTextClipped(t);
            await _close(t);
          });
        }
      }
    });
  }

  // Controls: at 1x and 1.3x on a wide phone (860 dp in the test font is
  // about 430 dp in a real one) the layout is as before.
  Rect at(WidgetTester t, String text) => t.getRect(find.text(text).first);
  void sameLineAtRight(WidgetTester t, String left, String right) {
    final l = at(t, left);
    final r = at(t, right);
    expect(r.center.dy, closeTo(l.center.dy, 4), reason: '$right beside $left');
    expect(r.right, greaterThan(860 - 60), reason: '$right at the right');
  }

  testWidgets('control at 1.0x (860 dp): the name whole beside Back',
      (t) async {
    fitWindow(t, 860, 844 * 6, 1.0);
    await _open(t, 0);
    expectWholeOnOneLine(t, find.text(_name).first);
    await _close(t);
  });

  _photoViewerIsNamed();

  for (final s in [1.0, 1.3]) {
    testWidgets('control at ${s}x (860 dp): PAR-Q headings and their pills',
        (t) async {
      fitWindow(t, 860, 844 * 6, s);
      await _open(t, 2);
      sameLineAtRight(t, 'RISK LEVEL', 'MODERATE RISK');
      sameLineAtRight(t, 'INJURIES & LIMITATIONS', 'ACTIVE');
      await _close(t);
    });

    testWidgets('control at ${s}x (860 dp): Progress rows as before',
        (t) async {
      fitWindow(t, 860, 844 * 6, s);
      await _open(t, 3);
      expectWholeOnOneLine(t, find.text('WORKOUT INTELLIGENCE'));
      sameLineAtRight(t, 'Fat Target', '70g');
      // A session: its name, then its minutes and day at the right.
      final session = _row(t, 'Upper Body Hypertrophy — Push Emphasis');
      expect(session.length, 3);
      expect(session[1].center.dy, closeTo(session[0].center.dy, 4));
      expect(session[1].left, greaterThanOrEqualTo(session[0].right));
      expect(session[2].center.dy, closeTo(session[0].center.dy, 4));
      expect(session[2].right, greaterThan(860 - 60));
      // A weight: the weight, then its day at the right.
      final weight = _row(t, '68.4 kg');
      expect(weight.length, 2);
      expect(weight[1].center.dy, closeTo(weight[0].center.dy, 4));
      expect(weight[1].right, greaterThan(860 - 60));
      await _close(t);
    });
  }
}

// UX-38 · found by the A-G8 guard while this fix was checked: the photo
// viewer's close button (an icon in a GestureDetector) had no name, so a
// screen reader announced nothing for the only way out besides the backdrop.
// The guard had not counted it: its 420-character window happened to reach
// the next method's Text. It is named "Close", as every other close control
// the guard records (progress_screen, directory_screen, nutrition_screen).
void _photoViewerIsNamed() {
  testWidgets('UX-38: the photo viewer\'s close button is announced "Close"',
      (t) async {
    final semantics = t.ensureSemantics();
    fitWindow(t, 390, 844 * 16, 1.0);
    await _open(t, 3,
        page: () => {
              ..._page(),
              'progress_photos': [
                {'url': 'https://photos.invalid/p1.jpg'}
              ],
            });
    final photo = find.descendant(
        of: find.byType(GridView), matching: find.byType(ClipRRect));
    expect(photo, findsOneWidget, reason: 'premise: the photo is shown');
    await t.tap(photo);
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 250));
    }
    expect(find.byType(InteractiveViewer), findsOneWidget,
        reason: 'premise: the viewer is open');
    final close = find.bySemanticsLabel('Close');
    expect(close, findsOneWidget, reason: 'THE defect: no name');
    expect(t.getSemantics(close).flagsCollection.isButton, isTrue);
    await t.tap(close);
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 250));
    }
    expect(find.byType(InteractiveViewer), findsNothing,
        reason: 'Close closes the viewer');
    await _close(t);
    semantics.dispose();
  });
}

/// The texts of the row (the nearest Padding) that holds [first], in order.
List<Rect> _row(WidgetTester t, String first) {
  final row =
      find.ancestor(of: find.text(first).first, matching: find.byType(Padding));
  return find
      .descendant(of: row.first, matching: find.byType(Text))
      .evaluate()
      .map((e) => t.getRect(find.byElementPredicate((x) => x == e)))
      .toList();
}
