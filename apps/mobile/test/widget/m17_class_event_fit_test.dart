import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/class_detail_screen.dart';
import 'package:circle_fitness/features/classes/presentation/event_ticket_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-36 · a class's page and an event's ticket at large text.
//
// Found by a fit-matrix sweep (cplus-run/mission17/b4fit/probe_prefix.log;
// Action Center, Pods and the update-required screen fit):
//  * Class detail, at every size on every phone in the test font: the header
//    (emoji, name, instructor) in a 220 dp app bar that cannot grow
//    (class_detail_screen.dart:48); the instructor's name and role beside a
//    Spacer and the rating (:102); the place beside its icon (:140); from 2x,
//    "Capacity" beside "11/12" (:218).
//  * Event ticket: a date / time / place line — an icon and a text that could
//    not wrap (event_ticket_screen.dart:384) — at every size.
// The header grows with what it holds (220 dp as before when that fits, as
// the challenge's, UX-31); the instructor's name takes the row and the rating
// keeps its width; the place and an info line wrap; "Capacity" and its count
// use SpreadWrap (UX-21). Nothing is shrunk.
//
// Harness: a signed-in member over the row-checking PostgREST; the selected
// class overridden (in person, 11 of 12 booked); the ticket given one event.
// MOCKED.
// HOW TO SEE IT FAIL: class_detail_screen.dart and event_ticket_screen.dart
// from cplus-run/mission17/before_copies/ux36/ (failfirst/m17_ux36_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f455a';
const _place = 'Riverside Park North Pavilion';
const _coach = 'Coach Alexandria-Josephine Okonkwo';

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });
  setUp(() => server.reset());

  final overrides = [
    selectedClassProvider.overrideWith((ref) => FitnessClass(
          id: 'c1',
          title: 'Strength Foundations: Kettlebell Complexes',
          description: 'Full-body kettlebell complexes for strength and '
              'conditioning, all levels welcome.',
          category: ClassCategory.strength,
          status: ClassStatus.upcoming,
          startTime: DateTime.now().add(const Duration(days: 2)),
          durationMinutes: 45,
          capacity: 12,
          bookedCount: 11,
          waitlistCount: 0,
          instructor: ClassInstructor(
              id: 'i1', name: _coach, role: 'coach', rating: 4.9),
          location: _place,
          isVirtual: false,
          isBooked: false,
          isWaitlisted: false,
          tags: const ['strength', 'kettlebell'],
        )),
  ];
  final soon =
      DateTime.now().add(const Duration(days: 3)).toUtc().toIso8601String();
  final event = <String, dynamic>{
    'id': 'e1',
    'title': 'Sunrise Trail Run and Community Breakfast Social',
    'description': 'A 5k trail loop at an easy pace, then breakfast together.',
    'event_date': soon,
    'location': _place,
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

  // Each screen, and a text that says it is shown with its content.
  final screens = <String, (Widget Function(), String)>{
    'Class detail': (() => const ClassDetailScreen(), 'Capacity'),
    'Event ticket': (() => EventTicketScreen(event: event), _place),
  };

  for (final MapEntry(key: name, value: (screen, premise)) in screens.entries) {
    group(name, () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk', (t) async {
            final seen = recordOverflows();
            fitWindow(t, w, h * 4, s);
            await open(t, screen());
            expect(find.text(premise), findsWidgets, reason: 'premise');
            expect(overflowsIn(t, seen, find.byType(Router<Object>)), isEmpty,
                reason: 'THE defect: a row overflowed');
            expectTextNotShrunk(t, find.byType(Router<Object>), s);
            // M17 · UX-51: and no text cut off by a fixed-size box.
            expectNoTextClipped(t, find.byType(Router<Object>));
            await close(t);
          });
        }
      }
    });
  }

  // Controls: at 1x and 1.3x on a wide phone (860 dp in the test font is
  // about 430 dp in a real one) the layout is as before.
  for (final s in [1.0, 1.3]) {
    testWidgets('control at ${s}x (860 dp): the class page as before',
        (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const ClassDetailScreen());
      if (s == 1.0) {
        expect(t.getSize(find.byType(FlexibleSpaceBar)).height, 220,
            reason: 'the header keeps its 220 dp when it fits');
      }
      // The instructor's name (the second: the first is in the header) and
      // the rating at the right of its line.
      final name = t.getRect(find.text(_coach).last);
      final rating = t.getRect(find.text('4.9'));
      expect(rating.top, lessThan(name.bottom));
      expect(rating.left, greaterThan(name.left + 400));
      expectWholeOnOneLine(t, find.text(_place));
      final capacity = t.getRect(find.text('Capacity'));
      final count = t.getRect(find.text('11/12'));
      expect(count.center.dy, closeTo(capacity.center.dy, 2));
      expect(count.left, greaterThan(capacity.left + 400));
      await close(t);
    });

    testWidgets(
        'control at ${s}x (860 dp): the ticket\'s place whole beside '
        'its icon', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, EventTicketScreen(event: event));
      expectWholeOnOneLine(t, find.text(_place));
      await close(t);
    });
  }
}
