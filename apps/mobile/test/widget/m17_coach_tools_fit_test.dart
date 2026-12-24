import 'dart:ui' show SemanticsAction, Tristate;

import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/coach_classes_screen.dart';
import 'package:circle_fitness/features/classes/presentation/create_class_screen.dart';
import 'package:circle_fitness/features/exercise_database/presentation/create_exercise_screen.dart';
import 'package:circle_fitness/features/vendor/presentation/vendor_portal_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-37 · a coach's classes, a new class, a new exercise and an
// event's attendees at large text.
//
// Found by a fit-matrix sweep (cplus-run/mission17/b5fit/probe_prefix.log; an
// event's agenda fits):
//  * My Classes: a class's time and "11/12 booked" in a Row that could not
//    wrap (coach_classes_screen.dart:105) — from 1x on 320–390 dp in the test
//    font, from 1.3x everywhere.
//  * New class: the date and time pickers, an icon and a text that could not
//    wrap (create_class_screen.dart:312) — at 2x and 3x.
//  * Create Exercise: the header — Back, the title, "Import JSON" and "Save"
//    in one Row (create_exercise_screen.dart:1226) — from 1x on 320–360 dp.
//  * Attendees: "Registered", "Checked In" and "Pending" spread across a Row
//    that could not wrap (vendor_portal_screen.dart:537) — from 1x on
//    320–360 dp, from 1.3x everywhere.
// The time and the count wrap beside their icons and the count goes under the
// time when the two do not fit; a picker's value wraps; Import JSON and Save
// go under the title when the three do not fit; a count goes to the next line
// when the three do not fit. Nothing is shrunk.
//
// Harness: a signed-in coach over the row-checking PostgREST; the coach's
// classes overridden (two, in person, 11 of 12 booked); an event the coach
// listed, with no registrations yet. MOCKED.
// HOW TO SEE IT FAIL: the four files from
// cplus-run/mission17/before_copies/ux37/ (failfirst/m17_ux37_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f455b';

FitnessClass _class(String id) => FitnessClass(
      id: id,
      title: 'Strength Foundations: Kettlebell Complexes',
      description: 'Full-body kettlebell complexes for strength.',
      category: ClassCategory.strength,
      status: ClassStatus.upcoming,
      startTime: DateTime.now().add(const Duration(days: 2)),
      durationMinutes: 45,
      capacity: 12,
      bookedCount: 11,
      waitlistCount: 3,
      instructor: ClassInstructor(
          id: _uid,
          name: 'Coach Alexandria-Josephine Okonkwo',
          role: 'coach',
          rating: 4.9),
      location: 'Riverside Park North Pavilion',
      isVirtual: false,
      isBooked: false,
      isWaitlisted: false,
      tags: const ['strength', 'kettlebell'],
    );

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });
  setUp(() => server.reset());

  final overrides = [
    myCreatedClassesProvider
        .overrideWith((ref) async => [_class('c1'), _class('c2')]),
  ];
  final event = <String, dynamic>{
    'id': 'e1',
    'title': 'Sunrise Trail Run and Community Breakfast Social',
    'event_date':
        DateTime.now().add(const Duration(days: 3)).toUtc().toIso8601String(),
    'location': 'Riverside Park North Pavilion',
    'is_free': false,
    'price': 12.5,
  };

  Future<void> open(WidgetTester t, Widget screen) async {
    final router =
        GoRouter(routes: [GoRoute(path: '/', builder: (_, __) => screen)]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
        overrides: overrides, child: MaterialApp.router(routerConfig: router)));
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 250));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  // Each screen, a text that says it is shown with its content (for the new
  // class, one below the date and time pickers: the form is a lazy list), and
  // how many phone-heights tall the window is so that content is built.
  final screens = <String, (Widget Function(), String, int)>{
    'My Classes': (() => const CoachClassesScreen(), '11/12 booked', 4),
    'New class': (() => const CreateClassScreen(), 'Duration (minutes)', 8),
    'Create Exercise': (() => const CreateExerciseScreen(), 'BASICS', 4),
    'Attendees': (
      () => EventAttendeesScreen(event: event, owner: _uid),
      'Checked In',
      4
    ),
  };

  for (final MapEntry(key: name, value: (screen, premise, tall))
      in screens.entries) {
    group(name, () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk', (t) async {
            final seen = recordOverflows();
            fitWindow(t, w, h * tall, s);
            await open(t, screen());
            expect(find.text(premise), findsWidgets, reason: 'premise');
            expect(overflowsIn(t, seen, find.byType(Router<Object>)), isEmpty,
                reason: 'THE defect: a row overflowed');
            expectTextNotShrunk(t, find.byType(Router<Object>), s);
            // M17 · UX-52: and no text cut off by a fixed-size box. The
            // tab labels are not checked: Flutter fixes a tab's height, as
            // an app bar's (recorded on UX-51). Mission 18 · R4-F5: only on
            // the screen that has tabs ('Create Exercise'); the others are checked whole,
            // and a cut tab label is printed (M18-EXEMPT-CUT).
            expectNoTextClipped(t, find.byType(Router<Object>),
                alsoExempt: name == 'Create Exercise' ? {TabBar} : const {});
            await close(t);
          });
        }
      }
    });
  }

  // Controls: at 1x and 1.3x on a wide phone (860 dp in the test font is
  // about 430 dp in a real one) the layout is as before.
  for (final s in [1.0, 1.3]) {
    testWidgets(
        'control at ${s}x (860 dp): a class\'s count on its time\'s '
        'line', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const CoachClassesScreen());
      final time = t.getRect(find.textContaining(' · ').first);
      final count = t.getRect(find.text('11/12 booked').first);
      expect(count.center.dy, closeTo(time.center.dy, 2));
      expect(count.left, greaterThan(time.right));
      await close(t);
    });

    testWidgets('control at ${s}x (860 dp): a picker\'s time whole', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const CreateClassScreen());
      expectWholeOnOneLine(t, find.text('7:00 AM'));
      await close(t);
    });

    testWidgets(
        'control at ${s}x (860 dp): Import JSON and Save at the '
        'right of the title', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const CreateExerciseScreen());
      final title = t.getRect(find.text('Create Exercise'));
      final import = t.getRect(find.text('Import JSON'));
      final save = t.getRect(find.text('Save'));
      expect(import.center.dy, closeTo(title.center.dy, 2));
      expect(save.center.dy, closeTo(title.center.dy, 2));
      expect(import.left, greaterThan(title.right));
      expect(save.left, greaterThan(import.right));
      expect(save.right, greaterThan(860 - 60),
          reason: 'Save at the right of the header');
      await close(t);
    });

    testWidgets('control at ${s}x (860 dp): the three counts on one line',
        (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, EventAttendeesScreen(event: event, owner: _uid));
      final a = t.getRect(find.text('Registered'));
      final b = t.getRect(find.text('Checked In'));
      final c = t.getRect(find.text('Pending'));
      expect(b.center.dy, closeTo(a.center.dy, 2));
      expect(c.center.dy, closeTo(a.center.dy, 2));
      expect(b.left, greaterThan(a.right));
      expect(c.left, greaterThan(b.right));
      await close(t);
    });
  }

  // M17 · UX-57 (a guard, not a fix): a screen reader names each switch by
  // the label drawn beside it (on Create Exercise's Basics tab, the label and
  // its line below). It already did when this was written — these keep it so;
  // the vendor portal's "Free event" switch did not (UX-56).
  void namedSwitch(String name, {bool exact = true}) {
    final f = find.semantics.byPredicate((n) {
      final d = n.getSemanticsData();
      return (exact ? d.label == name : d.label.startsWith(name)) &&
          d.flagsCollection.isToggled != Tristate.none;
    });
    expect(f, findsOne, reason: 'no switch named "$name"');
    final node = f.evaluate().single;
    expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue,
        reason: 'a screen reader cannot press "$name"');
  }

  testWidgets('New class: each switch is named by its label', (t) async {
    fitWindow(t, 860, 844 * 8, 1.0);
    await open(t, const CreateClassScreen());
    for (final name in ['Online group call', 'Charge for this class']) {
      expect(find.text(name), findsOneWidget, reason: 'premise');
      namedSwitch(name);
    }
    await close(t);
  });

  testWidgets('Create Exercise: each Basics switch is named by its label',
      (t) async {
    fitWindow(t, 860, 844 * 4, 1.0);
    await open(t, const CreateExerciseScreen());
    for (final name in [
      'Beginner Friendly',
      'Video Required',
      'Track PRs',
      'Track RPE'
    ]) {
      expect(find.text(name), findsOneWidget, reason: 'premise');
      namedSwitch(name, exact: false);
    }
    await close(t);
  });
}
