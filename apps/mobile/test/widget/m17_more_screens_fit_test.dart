import 'package:circle_fitness/features/classes/domain/whats_on_provider.dart';
import 'package:circle_fitness/features/classes/presentation/events_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_directory_screen.dart';
import 'package:circle_fitness/features/home/presentation/splash_screen.dart';
import 'package:circle_fitness/features/onboarding/presentation/onboarding_screen.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:circle_fitness/features/payments/presentation/coach_payments_screen.dart';
import 'package:circle_fitness/features/payments/presentation/coach_plan_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-34 · Events, the coach's tools, and the welcome screens at
// large text.
//
// Found by a fit-matrix sweep (cplus-run/mission17/b2fit/probe_prefix.log):
//  * Events: a card's date, place and spots-left chips — an icon and a label
//    that could not wrap — ran off with a long place, at every size.
//  * Coach Directory: nine tools in square cards (a fixed 1:1 grid) — a
//    tool's name and line overflowed the square from 1x on 320–360 dp in the
//    test font, and from 1.3x everywhere; "COACH TOOLS" at 3x.
//  * Coach Payments: a status line ("Accept charges") beside its icon.
//  * Coach Plan: a plan's name and clients beside its price or "Current",
//    with a Spacer — from 1x on 320–390 dp in the test font.
//  * Onboarding: "12Circle Fitness" beside the logo; at 3x the welcome block
//    was taller than the screen.
//  * Splash: "Get Started" and its arrow in a fixed 56 dp button.
// Labels wrap (Flexible); a price goes under its plan's name when the two do
// not fit (SpreadWrap, UX-21); the tool cards sit two to a row and are
// square as before unless their text needs more, then as tall as it; the
// welcome block scrolls when it is taller than the screen; "Get Started" is
// AuthButton's fix (UX-33). Nothing is shrunk.
//
// Harness: a signed-in member over the row-checking PostgREST; the events
// read and the coach's payment reads overridden with one long event and a
// connected account on the Growth plan. MOCKED.
// HOW TO SEE IT FAIL: the six files from cplus-run/mission17/before_copies/ux34/
// (failfirst/m17_ux34_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f4558';
const _place = 'Riverside Park North Pavilion';

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });
  setUp(() => server.reset());

  final soon =
      DateTime.now().add(const Duration(days: 3)).toUtc().toIso8601String();
  final overrides = [
    whatsOnEventsProvider.overrideWith((ref) async => [
          {
            'id': 'e1',
            'title': 'Sunrise Trail Run and Community Breakfast Social',
            'description': 'A 5k trail loop at an easy pace, then breakfast.',
            'event_date': soon,
            'location': _place,
            'host_name': 'Coach Alexandria-Josephine Okonkwo',
            'max_capacity': 40,
            'current_registered': 39,
            'is_free': false,
            'price': 12.5,
          }
        ]),
    paymentAccountProvider.overrideWith((ref) => _uid),
    coachConnectStatusProvider.overrideWith((ref) async =>
        {'connected': true, 'charges_enabled': true, 'payouts_enabled': false}),
    coachRevenueProvider.overrideWith((ref) async => {
          'monthly': 12345.67,
          'lifetime': 1234567.89,
          'marketplace': 234567.0,
          'direct': 98765.43,
          'active_subscribers': 128.0,
          'active_packages': 37.0,
        }),
    coachBalanceProvider
        .overrideWith((ref) async => {'pending': 1234567, 'paid': 98765432}),
    coachPlanTierProvider.overrideWith((ref) async => 'growth'),
  ];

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
    'Events': (() => const EventsScreen(), _place),
    'Coach Directory': (() => const CoachDirectoryScreen(), 'Program Builder'),
    // A lazy list: at 3x on 320–360 dp the status lines are past what it
    // builds, so the premise is its first section.
    'Coach Payments': (() => const CoachPaymentsScreen(), 'This month'),
    'Coach Plan': (() => const CoachPlanScreen(), 'Up to 25 clients'),
    'Onboarding': (() => const OnboardingScreen(), 'I already have one'),
    'Splash': (() => const SplashScreen(), 'Get Started'),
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
            await close(t);
          });
        }
      }
    });
  }

  /// [b] is on [a]'s line, to its right.
  void beside(WidgetTester t, Finder a, Finder b, {double tolerance = 2}) {
    final ra = t.getRect(a);
    final rb = t.getRect(b);
    expect(rb.center.dy, closeTo(ra.center.dy, tolerance), reason: 'one line');
    expect(rb.left, greaterThan(ra.right - 1), reason: 'to its right');
  }

  Finder tapTarget(String text) => find
      .ancestor(of: find.text(text), matching: find.byType(GestureDetector))
      .first;

  // Controls: at 1x and 1.3x on a wide phone (860 dp in the test font is
  // about 430 dp in a real one) the layout is as before.
  for (final s in [1.0, 1.3]) {
    testWidgets('control at ${s}x (860 dp): an event\'s place beside its icon',
        (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const EventsScreen());
      expectWholeOnOneLine(t, find.text(_place));
      beside(t, find.byIcon(Icons.location_on_outlined), find.text(_place));
      await close(t);
    });

    testWidgets('control at ${s}x (860 dp): the tools two to a row', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const CoachDirectoryScreen());
      final a = t.getRect(tapTarget('Clients'));
      final b = t.getRect(tapTarget('Compliance'));
      expect(b.top, closeTo(a.top, 0.5), reason: 'side by side');
      expect(b.left, greaterThan(a.right));
      if (s == 1.0) {
        expect(a.height, closeTo(a.width, 0.5), reason: 'square, as before');
      }
      expectWholeOnOneLine(t, find.text('COACH TOOLS'));
      await close(t);
    });

    testWidgets('control at ${s}x (860 dp): a status line beside its icon',
        (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const CoachPaymentsScreen());
      expectWholeOnOneLine(t, find.text('Accept charges'));
      await close(t);
    });

    testWidgets(
        'control at ${s}x (860 dp): a plan\'s price at the right of '
        'its name', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const CoachPlanScreen());
      final name = t.getRect(find.text('Starter'));
      final price = t.getRect(find.text(r'$99'));
      expect(price.top, lessThan(name.bottom), reason: 'on the name\'s line');
      expect(price.left, greaterThan(name.left + 400), reason: 'at the right');
      await close(t);
    });

    testWidgets(
        'control at ${s}x (860 dp): "12Circle Fitness" whole beside '
        'the logo', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const OnboardingScreen());
      expectWholeOnOneLine(t, find.text('12Circle Fitness'));
      // The welcome block at the bottom of the screen, as before.
      expect(t.getRect(find.text('I already have one')).bottom,
          greaterThan(844 * 4 - 120));
      await close(t);
    });

    testWidgets(
        'control at ${s}x (860 dp): "Get Started" whole beside its '
        'arrow in a 56 dp button', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const SplashScreen());
      expect(t.getSize(tapTarget('Get Started')).height, 56);
      expectWholeOnOneLine(t, find.text('Get Started'));
      beside(t, find.text('Get Started'),
          find.byIcon(Icons.arrow_forward_rounded));
      // Under its Spacer, at the bottom of the screen, as before.
      expect(t.getRect(tapTarget('Get Started')).bottom,
          greaterThan(844 * 4 - 200));
      await close(t);
    });
  }
}
