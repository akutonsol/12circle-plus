import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/choose_package_screen.dart';
import 'package:circle_fitness/features/coach/presentation/coach_availability_screen.dart';
import 'package:circle_fitness/features/coach/presentation/coach_business_screen.dart';
import 'package:circle_fitness/features/coach/presentation/coach_marketplace_screen.dart';
import 'package:circle_fitness/features/coach/presentation/coach_packages_screen.dart';
import 'package:circle_fitness/features/coach/presentation/weekly_review_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-22 · the coach marketplace and a coach's own tools at large
// text.
//
// Found by a fit-matrix sweep of the marketplace, Choose a package, Coaching
// Packages, Business Profile, Availability, Weekly Review and Continuous
// Coaching (Availability and Continuous Coaching fit all 16 cases):
//  * Marketplace: a coach card's price beside the name (from 1x on 320 dp),
//    the ELITE badge beside a long name, the rating, and the YRS EXP /
//    REVIEWS / "Read reviews" row.
//  * Choose a package: a package's price beside its details (from 1x on
//    320 dp) and the type beside CURRENT PLAN.
//  * Coaching Packages: a package's price beside its details (at 3x).
//  * Business Profile: "+ Add" beside a section title ("Transformation
//    Photos", from 1x on 320 dp), and the 100 x 120 dp "Add Photo" tile,
//    whose words broke mid-word and overflowed it (from 2x).
//  * Weekly Review: "Completed week" beside its week picker (from 1.3x on
//    320 dp).
// A price now goes under the details when it needs more than 30% of the row;
// the badge, "+ Add", "Read reviews" and the week picker wrap; the tile grows
// with its words. Nothing is shrunk.
//
// Harness: a signed-in member (the marketplace, Choose a package) or coach
// over the row-checking PostgREST; the marketplace's coaches, the coach's
// clients and the payout status overridden; the screens in a GoRouter.
// MOCKED.
// HOW TO SEE IT FAIL: the five screens from
// cplus-run/mission17/before_copies/ux22/ (failfirst/m17_ux22_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f4547';
const _longPkg = 'Twelve-Week Transformation Programme';

final _pkgs = [
  {
    'id': 'pk-1',
    'coach_id': _uid,
    'name': _longPkg,
    'description':
        'Weekly check-ins, a custom training block and nutrition coaching.',
    'price': 249.0,
    'sessions': 12,
    'type': 'monthly',
    'active': true,
  },
  {
    'id': 'pk-2',
    'coach_id': _uid,
    'name': 'Single Session',
    'description': 'One call.',
    'price': 49.0,
    'sessions': 1,
    'type': 'per_session',
    'active': true,
  },
];

/// Mission 18 · R4-F3: screens with no horizontal list in their source (so
/// expectStripTextNotClipped has nothing to measure on them). Checked by
/// grepping each screen's file for `Axis.horizontal`: none.
const _noStrip = {
  'Choose a package',
  'Coaching Packages',
  'Availability',
  'Weekly Review'
};

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    final soon =
        DateTime.now().toUtc().add(const Duration(days: 2)).toIso8601String();
    server.reads['coach_packages'] = _pkgs;
    server.reads['user_profiles'] = {
      'id': _uid,
      'role': 'coach',
      'first_name': 'Alexandria-Josephine',
      'last_name': 'Okonkwo-Barrington',
      'tagline': 'Stronger every week, whatever your starting point.',
      'specialties': ['Strength', 'Hypertrophy', 'Mobility'],
    };
    server.reads['coach_availability'] = [
      {
        'id': 'sl-1',
        'coach_id': _uid,
        'slot_time': soon,
        'duration_minutes': 45,
        'is_booked': false,
        'call_type': 'video',
      },
    ];
    server.reads['coaching_calls'] = [
      {
        'id': 'cc-1',
        'scheduled_at': soon,
        'duration_minutes': 45,
        'call_type': 'video',
        'status': 'scheduled',
        'availability_slot_id': 'sl-9',
        'client_id': 'c1',
        'client': {
          'first_name': 'Maximiliana',
          'last_name': 'Featherstonehaugh'
        },
      },
    ];
    server.reads['workout_programs'] = [
      {
        'id': 'wp-1',
        'name': 'Upper Body Hypertrophy Block',
        'engine_generated': false,
        'coach_id': _uid,
        'program_workouts': [
          {'count': 4}
        ],
      },
    ];
  });

  Future<void> open(WidgetTester t, Widget screen, String role) async {
    final router =
        GoRouter(routes: [GoRoute(path: '/', builder: (_, __) => screen)]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': role}),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
        coachConnectStatusProvider.overrideWith((ref) async => {
              'charges_enabled': true,
              'payouts_enabled': true,
              'details_submitted': true,
            }),
        coachClientsProvider.overrideWith((ref) async => [
              {
                'id': 'c1',
                'first_name': 'Maximiliana',
                'last_name': 'Featherstonehaugh'
              },
            ]),
        coachMarketplaceProvider.overrideWith((ref) async => [
              {
                'id': 'c1',
                'first_name': 'Alexandria-Josephine',
                'last_name': 'Okonkwo-Barrington',
                'coach_title': 'Strength & Conditioning Specialist',
                'tagline': 'Stronger every week, whatever your starting point.',
                'bio': 'Fifteen years coaching.',
                'specialties': ['Strength', 'Hypertrophy', 'Mobility'],
                'pricing_monthly': 249,
                'years_experience': 15,
                'rating_avg': 4.9,
                'review_count': 128,
                'is_featured': true,
                'plan_tier': 'elite',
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

  // Each screen, who opens it, and a text that says it is shown with its
  // content.
  final screens = <String, (Widget Function(), String, String)>{
    'Marketplace': (
      () => const CoachMarketplaceScreen(),
      'client',
      'Read reviews'
    ),
    'Choose a package': (
      () => const ChoosePackageScreen(
          coachId: 'c1', coachName: 'Alexandria-Josephine Okonkwo-Barrington'),
      'client',
      _longPkg
    ),
    'Coaching Packages': (() => const CoachPackagesScreen(), 'coach', _longPkg),
    'Business Profile': (
      () => const CoachBusinessScreen(),
      'coach',
      'Add Photo'
    ),
    'Availability': (
      () => const CoachAvailabilityScreen(),
      'coach',
      'Maximiliana Featherstonehaugh'
    ),
    'Weekly Review': (
      () => const WeeklyReviewScreen(),
      'coach',
      'Completed week'
    ),
  };

  for (final MapEntry(key: name, value: (screen, role, premise))
      in screens.entries) {
    group(name, () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk', (t) async {
            final seen = recordOverflows();
            fitWindow(t, w, h * 4, s);
            await open(t, screen(), role);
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
            await close(t);
          });
        }
      }
    });
  }

  // The test font is about twice as wide as a phone's: 860 dp here is about
  // 430 on a phone, where a package's or a coach's price fits beside its
  // details; the other controls stay at 390 dp.
  group('controls at 1x: as before', () {
    testWidgets(
        'Marketplace (860 dp): the price beside the name; "Read reviews" '
        'beside the stats, at the right edge', (t) async {
      fitWindow(t, 860, 844 * 4, 1.0);
      await open(t, const CoachMarketplaceScreen(), 'client');
      final title = t.getRect(find.text('Strength & Conditioning Specialist'));
      final price = t.getRect(find.text(r'$249'));
      expect(price.left, greaterThan(title.right));
      expect(price.top, lessThan(title.bottom), reason: 'in the header row');
      final reviews = t.getRect(find.text('REVIEWS'));
      final read = t.getRect(find.byType(TextButton).first);
      expect(read.left, greaterThan(reviews.right));
      expect(read.top, lessThan(reviews.bottom), reason: 'same row');
      final packages = t.getRect(find.byType(OutlinedButton).first);
      expect(read.right, closeTo(packages.right, 0.5),
          reason: 'at the right edge of the card');
      await close(t);
    });

    for (final (name, screen, role) in [
      (
        'Choose a package',
        () => const ChoosePackageScreen(
            coachId: 'c1',
            coachName: 'Alexandria-Josephine Okonkwo-Barrington'),
        'client'
      ),
      ('Coaching Packages', () => const CoachPackagesScreen(), 'coach'),
    ]) {
      testWidgets('$name (860 dp): a package\'s price beside its details',
          (t) async {
        fitWindow(t, 860, 844 * 4, 1.0);
        await open(t, screen(), role);
        final desc = t.getRect(
            find.text('Weekly check-ins, a custom training block and nutrition '
                'coaching.'));
        final price = t.getRect(find.text(r'$249/mo'));
        // (Coaching Packages puts no gap between them.)
        expect(price.left, greaterThanOrEqualTo(desc.right - 0.5));
        expect(price.top, lessThan(desc.bottom), reason: 'same row');
        await close(t);
      });
    }

    testWidgets(
        'Business Profile (390 dp): "+ Add" beside Certifications at the '
        'right edge; the Add Photo tile is 100 x 120 dp', (t) async {
      fitWindow(t, 390, 844 * 4, 1.0);
      await open(t, const CoachBusinessScreen(), 'coach');
      final title = t.getRect(find.text('Certifications'));
      final add = t.getRect(find.text('+ Add').first);
      expect(add.left, greaterThan(title.right));
      expect((add.center.dy - title.center.dy).abs(), lessThan(2));
      // The page's 20 dp padding, then the pill's own 10.
      expect(add.right, closeTo(390 - 20 - 10, 0.5));
      final tile = find
          .ancestor(
              of: find.text('Add Photo'), matching: find.byType(Container))
          .first;
      expect(t.getSize(tile), const Size(100, 120));
      await close(t);
    });

    testWidgets(
        'Weekly Review (390 dp): the week picker beside "Completed week", '
        'at the right edge', (t) async {
      fitWindow(t, 390, 844 * 4, 1.0);
      await open(t, const WeeklyReviewScreen(), 'coach');
      final label = t.getRect(find.text('Completed week'));
      final picker = t.getRect(find.byType(DropdownButton<int>));
      expect(picker.left, greaterThan(label.right));
      expect((picker.center.dy - label.center.dy).abs(), lessThan(4));
      expect(picker.right, closeTo(390 - 16, 0.5), reason: 'the list padding');
      await close(t);
    });
  });
}
