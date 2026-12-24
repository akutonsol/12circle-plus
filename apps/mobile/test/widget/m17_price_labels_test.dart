import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/coach_classes_screen.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/coach/presentation/choose_package_screen.dart';
import 'package:circle_fitness/features/coach/presentation/coach_marketplace_screen.dart';
import 'package:circle_fitness/features/coach/presentation/coach_packages_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:circle_fitness/features/payments/presentation/manage_subscription_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · MNY-2 · a price is shown as it is charged.
//
// Since MNY-1 a coach can set a price in cents ($149.99 a month, $24.50 a
// session, a client's custom $149.50), and a class can cost $12.50. Every
// place that showed a price did so with `toStringAsFixed(0)`, so:
//  * the marketplace showed a coach's $49.99 as "$50", and "Sessions from
//    $24.50" as "$25" (`toStringAsFixed` rounds half away from zero);
//  * Choose a package showed a package of $149.99 as "$150/mo", and its
//    button said "Continue to payment · $150/mo" — the member was then asked
//    for $149.99;
//  * Manage Subscription showed a custom $149.50 as "$150/mo";
//  * a coach's own Coaching Packages and My Classes showed the rounded price.
// A price is now shown as the field shows it (priceFieldText): whole dollars
// as before ("$249"), anything else to the cent ("$49.99", "$24.50").
//
// Harness: m17_coach_fit_test's — a signed-in member or coach over the
// row-checking PostgREST, the marketplace's coaches, the member's coaches and
// the coach's classes overridden; the real screens in a GoRouter. MOCKED.
// HOW TO SEE IT FAIL: the files from cplus-run/mission17/before_copies/mny2/
// (failfirst/m17_mny2_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f4d52';

/// The prices a case seeds, and what each place must show.
class _Case {
  const _Case(this.name,
      {required this.coachMonthly,
      required this.monthly,
      required this.session,
      required this.pack,
      required this.custom,
      required this.klass,
      required this.card,
      required this.monthlyText,
      required this.sessionText,
      required this.packText,
      required this.fromLine,
      required this.button,
      required this.subscription,
      required this.klassText});
  final String name;
  final num coachMonthly, monthly, session, pack, custom, klass;
  final String card,
      monthlyText,
      sessionText,
      packText,
      fromLine,
      button,
      subscription,
      klassText;
}

const _cases = [
  _Case('THE defect: prices in cents',
      coachMonthly: 49.99,
      monthly: 149.99,
      session: 24.5,
      pack: 199.95,
      custom: 149.5,
      klass: 12.5,
      card: r'$49.99',
      monthlyText: r'$149.99/mo',
      sessionText: r'$24.50/session',
      packText: r'$199.95',
      fromLine: r'Sessions from $24.50  ·  Packs from $199.95  ·  '
          r'Monthly from $149.99/mo',
      button: r'Continue to payment · $149.99/mo',
      subscription: r'Strength · $149.50/mo',
      klassText: r'$12.50'),
  _Case('control: whole dollars, as before',
      coachMonthly: 249,
      monthly: 249,
      session: 49,
      pack: 199,
      custom: 150,
      klass: 15,
      card: r'$249',
      monthlyText: r'$249/mo',
      sessionText: r'$49/session',
      packText: r'$199',
      fromLine: r'Sessions from $49  ·  Packs from $199  ·  '
          r'Monthly from $249/mo',
      button: r'Continue to payment · $249/mo',
      subscription: r'Strength · $150/mo',
      klassText: r'$15'),
];

List<Map<String, Object?>> _packages(_Case c) => [
      for (final (id, name, type, price, sessions) in [
        ('pk-m', 'Monthly Coaching', 'monthly', c.monthly, 4),
        ('pk-s', 'Single Session', 'per_session', c.session, 1),
        ('pk-b', 'Ten Pack', 'bulk', c.pack, 10),
      ])
        {
          'id': id,
          'coach_id': 'c1',
          'name': name,
          'description': '',
          'price': price,
          'sessions': sessions,
          'type': type,
          'active': true,
        },
    ];

FitnessClass _class(num price) => FitnessClass(
      id: 'cl-1',
      title: 'Kettlebell Basics',
      description: 'Full-body kettlebell work.',
      category: ClassCategory.strength,
      status: ClassStatus.upcoming,
      startTime: DateTime.now().add(const Duration(days: 2)),
      durationMinutes: 45,
      capacity: 12,
      bookedCount: 3,
      waitlistCount: 0,
      instructor: ClassInstructor(
          id: _uid, name: 'Coach Avery', role: 'coach', rating: 4.9),
      location: 'North Pavilion',
      isVirtual: false,
      isBooked: false,
      isWaitlisted: false,
      price: price.toDouble(),
      tags: const ['strength'],
    );

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() => server.reset());

  Future<void> open(WidgetTester t, Widget screen, String role, _Case c) async {
    fitWindow(t, 860, 844 * 4, 1.0);
    server.reads['coach_packages'] = _packages(c);
    final router =
        GoRouter(routes: [GoRoute(path: '/', builder: (_, __) => screen)]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': role}),
        clientPlanProvider.overrideWith((ref) async =>
            role == 'client' ? ClientPlan.coachGuided : ClientPlan.selfGuided),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
        coachConnectStatusProvider.overrideWith((ref) async => {
              'charges_enabled': true,
              'payouts_enabled': true,
              'details_submitted': true,
            }),
        coachClientsProvider.overrideWith((ref) async => const []),
        coachMarketplaceProvider.overrideWith((ref) async => [
              {
                'id': 'c1',
                'first_name': 'Avery',
                'last_name': 'Stone',
                'coach_title': 'Strength Coach',
                'specialties': ['Strength'],
                'pricing_monthly': c.coachMonthly,
                'years_experience': 6,
                'rating_avg': 4.8,
                'review_count': 12,
              },
            ]),
        myCoachesProvider.overrideWith((ref) async => [
              {
                'id': 'rel-1',
                'coach_id': 'c1',
                'status': 'active',
                'specialty': 'strength',
                'monthly_price': c.custom,
                'coach': {
                  'first_name': 'Avery',
                  'last_name': 'Stone',
                  'pricing_monthly': c.coachMonthly,
                },
              },
            ]),
        myCreatedClassesProvider.overrideWith((ref) async => [_class(c.klass)]),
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

  for (final c in _cases) {
    group(c.name, () {
      testWidgets(
          'Marketplace: the coach\'s monthly price and the "from" prices',
          (t) async {
        await open(t, const CoachMarketplaceScreen(), 'client', c);
        expect(find.text('Strength Coach'), findsOneWidget, reason: 'premise');
        expect(find.text(c.card), findsOneWidget,
            reason: 'THE defect: the coach\'s price was rounded');
        expect(find.text(c.fromLine), findsOneWidget,
            reason: 'THE defect: a "from" price was rounded');
        await close(t);
      });

      testWidgets(
          'Choose a package: each card, and the button that goes to payment',
          (t) async {
        await open(
            t,
            const ChoosePackageScreen(coachId: 'c1', coachName: 'Avery'),
            'client',
            c);
        expect(find.text('Monthly Coaching'), findsOneWidget,
            reason: 'premise');
        expect(find.text(c.monthlyText), findsOneWidget,
            reason: 'THE defect: a package\'s price was rounded');
        expect(find.text(c.sessionText), findsOneWidget,
            reason: 'THE defect: a package\'s price was rounded');
        expect(find.text(c.packText), findsOneWidget,
            reason: 'THE defect: a package\'s price was rounded');
        await t.tap(find.text('Monthly Coaching'));
        await t.pump(const Duration(milliseconds: 100));
        expect(find.text(c.button), findsOneWidget,
            reason: 'THE defect: the button said another amount than the '
                'one charged');
        await close(t);
      });

      testWidgets('Coaching Packages (the coach\'s own): each card', (t) async {
        await open(t, const CoachPackagesScreen(), 'coach', c);
        expect(find.text('Monthly Coaching'), findsOneWidget,
            reason: 'premise');
        expect(find.text(c.monthlyText), findsOneWidget,
            reason: 'THE defect: a package\'s price was rounded');
        expect(find.text(c.sessionText), findsOneWidget,
            reason: 'THE defect: a package\'s price was rounded');
        expect(find.text(c.packText), findsOneWidget,
            reason: 'THE defect: a package\'s price was rounded');
        await close(t);
      });

      testWidgets('Manage Subscription: a coach\'s custom monthly price',
          (t) async {
        await open(t, const ManageSubscriptionScreen(), 'client', c);
        expect(find.text('Avery Stone'), findsOneWidget, reason: 'premise');
        expect(find.text(c.subscription), findsOneWidget,
            reason: 'THE defect: the price the client pays was rounded');
        await close(t);
      });

      testWidgets('My Classes (the coach\'s own): a paid class', (t) async {
        await open(t, const CoachClassesScreen(), 'coach', c);
        expect(find.text('Kettlebell Basics'), findsOneWidget,
            reason: 'premise');
        expect(find.text(c.klassText), findsOneWidget,
            reason: 'THE defect: a class\'s price was rounded');
        await close(t);
      });
    });
  }
}
