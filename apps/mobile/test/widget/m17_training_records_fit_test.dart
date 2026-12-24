import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/data/exercise_database_service.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:circle_fitness/features/exercise_database/domain/exercise_database_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/exercise_database_screen.dart';
import 'package:circle_fitness/features/exercise_database/presentation/exercise_detail_screen.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/exercise_library_screen.dart';
import 'package:circle_fitness/features/workout/presentation/strength_progression_screen.dart';
import 'package:circle_fitness/features/workout/presentation/workout_history_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-20 · a member's training records at large text.
//
// Found by a fit-matrix sweep of the workout history, strength progression,
// exercise library, exercise database and exercise detail screens (each
// overflowed; nine places):
//  * History: a session's time / kcal chips beside its title (from 2x).
//  * Strength: a session row's date and three pills (from 1x on 320 dp), and
//    the chart's dates (from 2x).
//  * Library: a card's equipment and "View Details" (from 1x).
//  * Database: the "Exercise Database" title beside its icons (all 16 cases in
//    the test font), the result count / Clear filters line, and a grid card's
//    level / category badges (from 2x).
//  * Detail: a section title (from 1.3x) and an alternative's chip.
// Rows that do not fit now wrap or stack; the chart shows its first and last
// date when all do not fit (as Progress's, UX-14). Nothing is shrunk.
//
// Harness: a signed-in member over the row-checking PostgREST; the history,
// progression and exercise providers overridden; the screens in a GoRouter
// (Detail reads its route). MOCKED.
// HOW TO SEE IT FAIL: the five screens from
// cplus-run/mission17/before_copies/ux20/ (failfirst/m17_ux20_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f4546';
const _title = 'Upper Body Hypertrophy — Week 3';

/// Mission 18 · R4-F3: screens with no horizontal list in their source (so
/// expectStripTextNotClipped has nothing to measure on them). Checked by
/// grepping each screen's file for `Axis.horizontal`: none.
const _noStrip = {
  'Workout History',
  'Strength Progression',
  'Exercise Database',
  'Exercise Detail'
};

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() => server.reset());

  final ExerciseDetail bench =
      ExerciseDatabaseService().getAllExercises().first;
  final now = DateTime.now().toUtc();
  String day(int weeksAgo) => now
      .subtract(Duration(days: 7 * weeksAgo))
      .toIso8601String()
      .substring(0, 10);

  Future<void> open(WidgetTester t, Widget screen) async {
    final router =
        GoRouter(routes: [GoRoute(path: '/', builder: (_, __) => screen)]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'client'}),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
        memberPrefersMetricProvider.overrideWithValue(true),
        workoutHistoryProvider.overrideWith((ref) async => [
              {
                'id': 'ws-1',
                'workout_title': _title,
                'completed_at':
                    now.subtract(const Duration(days: 1)).toIso8601String(),
                'started_at': now
                    .subtract(const Duration(days: 1, minutes: 52))
                    .toIso8601String(),
                'duration_seconds': 3120,
                'calories_burned': 412,
                'status': 'completed',
              },
            ]),
        globalApprovedExercisesProvider
            .overrideWith((ref) async => const <ExerciseDetail>[]),
        myExercisesProvider
            .overrideWith((ref) async => const <ExerciseDetail>[]),
        selectedExerciseDetailProvider.overrideWith((ref) => bench),
        loggedExerciseNamesProvider
            .overrideWith((ref) async => ['Barbell Back Squat']),
        exerciseProgressionProvider.overrideWith((ref, name) async => [
              for (var i = 0; i < 4; i++)
                {
                  'date': '${day(4 - i)}T12:00:00Z',
                  'max_weight': 100 + 2.5 * i,
                  'sets_count': 5,
                  'total_volume': 2500 + 100 * i,
                },
            ]),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    for (var i = 0; i < 8; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  // Each screen, and a text that says it is shown with its content.
  final screens = <String, (Widget Function(), String)>{
    'Workout History': (() => const WorkoutHistoryScreen(), _title),
    'Strength Progression': (
      () => const StrengthProgressionScreen(),
      'SESSION HISTORY'
    ),
    'Exercise Library': (() => const ExerciseLibraryScreen(), 'View Details'),
    'Exercise Database': (() => const ExerciseDatabaseScreen(), 'VIEW DETAILS'),
    'Exercise Detail': (() => const ExerciseDetailScreen(), 'Alternatives'),
  };

  for (final MapEntry(key: name, value: (screen, premise)) in screens.entries) {
    group(name, () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk', (t) async {
            final seen = recordOverflows();
            // M17 · UX-50: five phone-heights (four until UX-50): at 3x on
            // 320 dp Strength's chosen exercise, now whole, pushed SESSION
            // HISTORY past what its lazy list builds in four.
            fitWindow(t, w, h * 5, s);
            await open(t, screen());
            expect(find.text(premise), findsWidgets, reason: 'premise');
            expect(overflowsIn(t, seen, find.byType(Router<Object>)), isEmpty,
                reason: 'THE defect: a row overflowed');
            expectTextNotShrunk(t, find.byType(Router<Object>), s);
            // M17 · UX-48: and no chip's words cut off by its strip.
            expectStripTextNotClipped(t, find.byType(Router<Object>),
                noStripReason: _noStrip.contains(name)
                    ? 'no horizontal list on this screen'
                    : null);
            // M17 · UX-50: nor any text's, anywhere on the screen.
            expectNoTextClipped(t, find.byType(Router<Object>));
            // M17 · UX-49: nor the premise's (VIEW DETAILS was, from 1.3x).
            expectTextNotClipped(t, find.text(premise));
            await close(t);
          });
        }
      }
    });
  }

  // M17 · REV-F-7 (found by probing the final review's R4-F4: text under a
  // SliverAppBar is exempt with the app bar): the exercise's header tags sat
  // in a Row with no right edge, so past the width they ran off the screen —
  // cut, with no overflow reported. Each tag is whole on the screen.
  group('Exercise Detail header tags', () {
    for (final MapEntry(key: w, value: h) in fitPhones.entries) {
      for (final s in fitScales) {
        testWidgets('$w dp at ${s}x: each tag is whole on the screen',
            (t) async {
          fitWindow(t, w, h * 5, s);
          await open(t, const ExerciseDetailScreen());
          expect(find.text('Alternatives'), findsWidgets, reason: 'premise');
          final tags = find
              .descendant(
                  of: find.byType(FlexibleSpaceBar),
                  matching: find.byType(RichText))
              .evaluate()
              .where((e) => !((e.renderObject! as RenderParagraph)
                          .text
                          .style
                          ?.fontFamily ??
                      '')
                  .contains('Icons'))
              .toList();
          expect(tags.length, greaterThanOrEqualTo(3),
              reason: 'premise: the three tags');
          for (final e in tags) {
            final r = t.getRect(find.byElementPredicate((x) => x == e));
            final text =
                (e.renderObject! as RenderParagraph).text.toPlainText();
            expect(r.left, greaterThanOrEqualTo(0), reason: '"$text" whole');
            expect(r.right, lessThanOrEqualTo(w.toDouble()),
                reason: 'THE defect: "$text" ran off the screen');
          }
          await close(t);
        });
      }
    }
  });

  // At 1x on 390 dp in the test font the chips left the title 94 dp:
  // "Hypertrophy" (165 dp) was broken mid-word. They now go under the date.
  testWidgets('History, 390 dp at 1x: the title is not broken mid-word',
      (t) async {
    fitWindow(t, 390, 844 * 4, 1.0);
    await open(t, const WorkoutHistoryScreen());
    final title = t.renderObject<RenderParagraph>(find.text(_title));
    final word = TextPainter(
        text: TextSpan(text: 'Hypertrophy', style: title.text.style),
        textDirection: TextDirection.ltr)
      ..layout();
    expect(title.size.width, greaterThanOrEqualTo(word.width - 0.5),
        reason: 'THE defect: the title was narrower than its longest word');
    word.dispose();
    await close(t);
  });

  // The test font is about twice as wide as a phone's: at 390 dp it already
  // squeezed the History title to 94 dp ("Hypertrophy" broken mid-word) and a
  // Strength row's date to 22 dp before the fix. 860 dp here is about 430 on
  // a phone, where those rows fit whole; the library and detail controls stay
  // at 390 dp.
  group('controls at 1x: as before', () {
    testWidgets('History (860 dp): the chips beside the title', (t) async {
      fitWindow(t, 860, 844 * 4, 1.0);
      await open(t, const WorkoutHistoryScreen());
      final title = t.getRect(find.text(_title));
      final chip = t.getRect(find.text('52:00'));
      expect(chip.left, greaterThanOrEqualTo(title.right - 0.5));
      expect(chip.top, lessThan(title.bottom + 24), reason: 'same row');
      await close(t);
    });

    testWidgets(
        'Strength (860 dp): a session row is one line; the chart shows every '
        'date', (t) async {
      fitWindow(t, 860, 844 * 4, 1.0);
      await open(t, const StrengthProgressionScreen());
      final date = t.getRect(find.text(day(1)));
      final vol = t.getRect(find.text('Vol 2800'));
      expect((date.center.dy - vol.center.dy).abs(), lessThan(2));
      for (var i = 1; i <= 4; i++) {
        // (Two charts — weight and volume — each label their dates.)
        expect(find.text(day(i).substring(5)), findsWidgets,
            reason: 'chart date ${day(i).substring(5)}');
      }
      await close(t);
    });

    testWidgets('Library (390 dp): equipment and View Details on one line',
        (t) async {
      fitWindow(t, 390, 844 * 4, 1.0);
      await open(t, const ExerciseLibraryScreen());
      final icon =
          t.getRect(find.byIcon(Icons.sports_gymnastics_outlined).first);
      final view = t.getRect(find.text('View Details').first);
      expect((icon.center.dy - view.center.dy).abs(), lessThan(4));
      expect(view.left, greaterThan(icon.right));
      await close(t);
    });

    testWidgets('Detail (390 dp): a section title is whole on one line',
        (t) async {
      fitWindow(t, 390, 844 * 4, 1.0);
      await open(t, const ExerciseDetailScreen());
      expectWholeOnOneLine(t, find.text('Alternatives'));
      await close(t);
    });

    // M17 · UX-49: the grid keeps two columns, and the card's button its
    // 32 dp, while the label fits on one line (390 dp at 1x in the test font).
    testWidgets('Exercise Database (390 dp): two columns, VIEW DETAILS 32 dp',
        (t) async {
      fitWindow(t, 390, 844 * 4, 1.0);
      await open(t, const ExerciseDatabaseScreen());
      final labels = find.text('VIEW DETAILS');
      expect(labels, findsWidgets, reason: 'premise');
      final button = find
          .ancestor(of: labels.first, matching: find.byType(Container))
          .first;
      expect(t.getSize(button).height, 32);
      expectWholeOnOneLine(t, labels.first);
      final cards = labels.evaluate().length;
      if (cards >= 2) {
        final a = t.getRect(labels.at(0));
        final b = t.getRect(labels.at(1));
        expect((a.center.dy - b.center.dy).abs(), lessThan(1),
            reason: 'two cards side by side');
      } else {
        fail('premise: two exercises in the grid (found $cards)');
      }
      await close(t);
    });

    // M17 · UX-50: the search field and the filters keep their size at 1x.
    testWidgets('Exercise Database (390 dp): search 46 dp, filters 40 dp',
        (t) async {
      fitWindow(t, 390, 844 * 4, 1.0);
      await open(t, const ExerciseDatabaseScreen());
      final search = find
          .ancestor(
              of: find.byType(TextField), matching: find.byType(Container))
          .first;
      expect(t.getSize(search).height, 46);
      final filters = find.ancestor(
          of: find.byWidgetPredicate((w) => w is DropdownButton<String>),
          matching: find.byType(AnimatedContainer));
      expect(filters, findsNWidgets(4), reason: 'premise: four filters');
      for (final f in filters.evaluate()) {
        expect(f.size!.height, 40);
      }
      await close(t);
    });

    // M17 · final review R1-F1: a filter opens from anywhere on its chip,
    // as it did when the dropdown filled the fixed 40 dp — not only from the
    // middle, where the dense dropdown sits.
    testWidgets('Exercise Database (390 dp): a filter opens from its edges',
        (t) async {
      fitWindow(t, 390, 844 * 4, 1.0);
      await open(t, const ExerciseDatabaseScreen());
      final filters = find.ancestor(
          of: find.byWidgetPredicate((w) => w is DropdownButton<String>),
          matching: find.byType(AnimatedContainer));
      expect(filters, findsNWidgets(4), reason: 'premise: four filters');
      final menu = find.byWidgetPredicate(
          (w) => w.runtimeType.toString().startsWith('_DropdownMenu<'));
      for (var i = 0; i < 4; i++) {
        final chip = t.getRect(filters.at(i));
        for (final y in [chip.top + 3, chip.bottom - 3]) {
          expect(menu, findsNothing, reason: 'premise: no menu open');
          await t.tapAt(Offset(chip.center.dx, y));
          await t.pumpAndSettle();
          expect(menu, findsOneWidget,
              reason: 'filter $i did not open from ${y - chip.top} dp down');
          t.state<NavigatorState>(find.byType(Navigator).last).pop();
          await t.pumpAndSettle();
        }
      }
      await close(t);
    });

    testWidgets('Strength (390 dp): the exercise picker is 48 dp', (t) async {
      fitWindow(t, 390, 844 * 4, 1.0);
      await open(t, const StrengthProgressionScreen());
      final picker = find.byWidgetPredicate((w) => w is DropdownButton<String>);
      expect(picker, findsOneWidget, reason: 'premise');
      expect(t.getSize(picker).height, 48);
      await close(t);
    });
  });
}
