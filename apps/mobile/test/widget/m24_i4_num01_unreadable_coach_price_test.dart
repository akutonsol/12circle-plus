import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/coach/presentation/choose_package_screen.dart';
import 'package:circle_fitness/features/coach/presentation/coach_marketplace_screen.dart';
import 'package:circle_fitness/features/coach/presentation/coach_packages_view_sheet.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:circle_fitness/features/payments/presentation/manage_subscription_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/rpc_answering_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// Mission 24 · Item 4 · batch X3 · NUM-01 (REVIEW_I4_NUMERIC): a coach's
// price that is not a finite number does not take the coach list, a coach's
// card or a package list down with it.
//
// `user_profiles.pricing_monthly`, `coach_packages.price` and
// `coach_client_relationships.monthly_price` are unconstrained `numeric`
// columns a coach writes. PostgREST sends a stored NaN or ±Infinity as the
// JSON strings "NaN", "Infinity", "-Infinity", and a huge finite value (1e400)
// as its 401 digits, which the JSON decoder reads as double.infinity (F1, F2).
// Every reader cast with `as num?`:
//  * availableCoachesProvider (the intake Choose Your Coach step) read every
//    coach's price inside one try, so ONE such coach made the step say
//    "Couldn't load coaches" for every member, with a Try again that failed
//    the same way;
//  * the marketplace card and its "from" line, the Choose a package cards,
//    the packages sheet and Manage Subscription threw in build (a string) or
//    printed "$Infinity" (1e400);
//  * PackageService.sortForDisplay (found here; not in the review's list) cast
//    the price while ordering a coach's packages, so two packages of one kind,
//    one of them unreadable, failed the whole read ("Couldn't load ...").
//
// They now read it with finiteNumberOrNull (recorded): an unreadable price is
// read as no price, and each site's existing no-price handling applies (`?? 0`,
// or Manage Subscription's fallback to the coach's own rate). No wording is
// added. NOT changed, by instruction: ChoosePackageScreen._save's checkout
// read (`price <= 0` is the free-package hand-off; what an unreadable price
// does at checkout is the owner's decision).
//
// MOCKED: RpcAnsweringPostgrest (RowCheckingPostgrest's signed-in fake), the
// coach list served raw so 1e400 can go out as its digits; the screens'
// other providers overridden as m17_price_labels_test does.
// HOW TO SEE IT FAIL: the lib files from
// cplus-run/mission24/impl/I4_X3/before/.

const _uid = '00000000-0000-4000-8000-00000000a501';

/// Stands for a numeric too large for a double: spliced into the raw body as
/// 1 followed by 400 zeros, which jsonEncode cannot write.
const _huge = '__HUGE__';
final _hugeDigits = '1${'0' * 400}';

class _Server extends RpcAnsweringPostgrest {
  _Server(super.uid);

  /// `public_profiles` rows, served raw.
  List<Map<String, Object?>> coaches = [];

  /// The coach list and the package rows go out raw, so a [_huge] price
  /// reaches the app as the server sends it.
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final rows = request.method != 'GET'
        ? null
        : path.endsWith('/rest/v1/public_profiles')
            ? coaches
            : path.endsWith('/rest/v1/coach_packages')
                ? reads['coach_packages']
                : null;
    if (rows != null) {
      final body = jsonEncode(rows).replaceAll('"$_huge"', _hugeDigits);
      return http.StreamedResponse(Stream.value(utf8.encode(body)), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

Map<String, Object?> _coach(
        String id, String first, String last, Object? price) =>
    {
      'id': id,
      'first_name': first,
      'last_name': last,
      'coach_title': 'Coach $first',
      'pricing_monthly': price,
      'max_clients': 20,
      'is_accepting_clients': true,
      'rating_avg': 0,
      'review_count': 0,
    };

Map<String, Object?> _pkg(String id, String name, String type, Object? price,
        {String coach = 'c-ok', int sessions = 1}) =>
    {
      'id': id,
      'coach_id': coach,
      'name': name,
      'description': '',
      'price': price,
      'sessions': sessions,
      'type': type,
      'active': true,
    };

void main() {
  late _Server server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.coaches = [];
    server.rpcAnswers['coach_active_client_counts'] = const [];
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  List<String> origins() => [for (final f in reported) f.origin];

  test(
      'premise (F2): a 401-digit number decodes to double.infinity, which '
      'passes `as num?`', () {
    final v = jsonDecode(_hugeDigits);
    expect(v, double.infinity);
    expect(v as num?, double.infinity);
  });

  group('availableCoachesProvider (the intake coach step\'s list)', () {
    Future<Map<String, double>> prices() async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      final list = await c.read(availableCoachesProvider.future);
      return {
        for (final r in list) r['id'] as String: r['pricing_monthly'] as double
      };
    }

    test(
        'THE defect: one coach\'s own price "NaN" — every coach is still '
        'listed; that one reads as no price, and it is recorded', () async {
      server.coaches = [
        _coach('c-nan', 'Nadia', 'Nan', 'NaN'),
        _coach('c-ok', 'Olive', 'Okay', 120),
      ];
      expect(await prices(), {'c-nan': 0.0, 'c-ok': 120.0},
          reason: 'THE defect: the whole list failed');
      expect(origins(), isNotEmpty);
      expect(origins().toSet(), {'finiteNumberOrNull'},
          reason: 'recorded as unreadable, and the list did not fail');
    });

    test(
        'THE defect: a monthly package\'s price "NaN" — every coach is still '
        'listed; the readable package is the fallback rate', () async {
      server.coaches = [
        _coach('c-pkg', 'Paul', 'Pack', null),
        _coach('c-ok', 'Olive', 'Okay', 120),
      ];
      server.reads['coach_packages'] = [
        _pkg('p1', 'Odd', 'monthly', 'NaN', coach: 'c-pkg'),
        _pkg('p2', 'Basic', 'monthly', 80, coach: 'c-pkg'),
      ];
      expect(await prices(), {'c-pkg': 80.0, 'c-ok': 120.0},
          reason: 'THE defect: the whole list failed');
      expect(origins().toSet(), {'finiteNumberOrNull'});
    });

    test('"Infinity": every coach is still listed; that one has no price',
        () async {
      server.coaches = [
        _coach('c-inf', 'Ivy', 'Inf', 'Infinity'),
        _coach('c-ok', 'Olive', 'Okay', 120),
      ];
      expect(await prices(), {'c-inf': 0.0, 'c-ok': 120.0},
          reason: 'THE defect: the whole list failed');
      expect(origins().toSet(), {'finiteNumberOrNull'});
    });

    test(
        '1e400 (decoded as Infinity, which passed the cast): no price, never '
        'an infinite one', () async {
      server.coaches = [
        _coach('c-huge', 'Hugo', 'Huge', _huge),
        _coach('c-ok', 'Olive', 'Okay', 120),
      ];
      expect(await prices(), {'c-huge': 0.0, 'c-ok': 120.0},
          reason: 'THE defect: the coach was listed at an infinite price');
      expect(origins().toSet(), {'finiteNumberOrNull'});
    });

    test('control: readable prices are read as before, nothing recorded',
        () async {
      server.coaches = [
        _coach('c-ok', 'Olive', 'Okay', 120),
        _coach('c-pkg', 'Paul', 'Pack', 0),
      ];
      server.reads['coach_packages'] = [
        _pkg('p2', 'Basic', 'monthly', 80, coach: 'c-pkg'),
        _pkg('p3', 'Plus', 'monthly', 99.5, coach: 'c-pkg'),
      ];
      expect(await prices(), {'c-ok': 120.0, 'c-pkg': 80.0});
      expect(origins(), isEmpty);
    });
  });

  testWidgets(
      'THE defect, as a member sees it: the intake Choose Your Coach step '
      'lists every coach, not "Couldn\'t load coaches"', (t) async {
    server.coaches = [
      _coach('c-nan', 'Nadia', 'Nan', 'NaN'),
      _coach('c-ok', 'Olive', 'Okay', 120),
      _coach('c-huge', 'Hugo', 'Huge', _huge),
    ];
    server.reads['user_profiles'] = {'id': _uid, 'onboarding_step': 23};
    // Wide: the coach card's rows overflow 430 dp in the test font (with any
    // price), which is not what this test is about.
    await t.binding.setSurfaceSize(const Size(1000, 2400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: IntakeFlowScreen())));
    for (var i = 0; i < 12; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Choose Your Coach'), findsOneWidget, reason: 'premise');
    expect(find.textContaining("Couldn't load coaches"), findsNothing,
        reason: 'THE defect: one coach\'s price failed the step');
    for (final n in [
      'Coach Nadia Nan',
      'Coach Olive Okay',
      'Coach Hugo Huge'
    ]) {
      expect(find.text(n), findsOneWidget, reason: n);
    }
    expect(find.text(r'From $120/mo'), findsOneWidget, reason: 'control');
    expect(find.textContaining('Infinity'), findsNothing);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  });

  group('the member\'s price displays', () {
    Future<void> open(WidgetTester t, Widget screen,
        {List<Map<String, Object?>> marketplace = const [],
        List<Map<String, dynamic>> myCoaches = const []}) async {
      fitWindow(t, 860, 844 * 4, 1.0);
      final router =
          GoRouter(routes: [GoRoute(path: '/', builder: (_, __) => screen)]);
      addTearDown(router.dispose);
      await t.pumpWidget(ProviderScope(
        overrides: [
          currentUserProvider
              .overrideWithValue(Supabase.instance.client.auth.currentUser),
          currentUserProfileProvider
              .overrideWith((ref) async => {'id': _uid, 'role': 'client'}),
          clientPlanProvider
              .overrideWith((ref) async => ClientPlan.coachGuided),
          tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
          coachConnectStatusProvider.overrideWith((ref) async => {
                'charges_enabled': true,
                'payouts_enabled': true,
                'details_submitted': true,
              }),
          coachClientsProvider.overrideWith((ref) async => const []),
          coachMarketplaceProvider.overrideWith((ref) async => marketplace),
          myCoachesProvider.overrideWith((ref) async => myCoaches),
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

    testWidgets(
        'Marketplace: a coach\'s "NaN" or infinite price — every card builds; '
        'that card shows no price', (t) async {
      server.reads['coach_packages'] = [
        _pkg('p-s', 'Single Session', 'per_session', 24.5),
      ];
      await open(t, const CoachMarketplaceScreen(), marketplace: [
        _coach('c-nan', 'Nadia', 'Nan', 'NaN'),
        _coach('c-huge', 'Hugo', 'Huge', double.infinity),
        _coach('c-ok', 'Olive', 'Okay', 49.99),
      ]);
      expect(t.takeException(), isNull,
          reason: 'THE defect: the card threw in build');
      for (final n in ['Nadia Nan', 'Hugo Huge', 'Olive Okay']) {
        expect(find.text(n), findsOneWidget, reason: n);
      }
      expect(find.text(r'$49.99'), findsOneWidget, reason: 'control');
      expect(find.textContaining('Infinity'), findsNothing,
          reason: 'THE defect: 1e400 printed as "\$Infinity"');
      expect(find.textContaining('NaN'), findsNothing);
      await close(t);
    });

    testWidgets(
        'Marketplace "from" line: a package price "NaN" is left out; the '
        'readable ones are still said', (t) async {
      server.reads['coach_packages'] = [
        _pkg('p-m', 'Monthly Coaching', 'monthly', 149.99),
        _pkg('p-b', 'Ten Pack', 'bulk', 'NaN', sessions: 10),
        _pkg('p-s', 'Single Session', 'per_session', 24.5),
      ];
      await open(t, const CoachMarketplaceScreen(),
          marketplace: [_coach('c-ok', 'Olive', 'Okay', 49.99)]);
      expect(t.takeException(), isNull);
      expect(find.text('Olive Okay'), findsOneWidget, reason: 'premise');
      expect(find.text(r'Sessions from $24.50  ·  Monthly from $149.99/mo'),
          findsOneWidget,
          reason: 'THE defect: the line threw');
      expect(find.textContaining("Couldn't load"), findsNothing);
      await close(t);
    });

    testWidgets(
        'Choose a package: a package priced "NaN" — every card builds; that '
        'card shows the no-price amount', (t) async {
      server.reads['coach_packages'] = [
        _pkg('p-nan', 'Odd Monthly', 'monthly', 'NaN'),
        _pkg('p-s', 'Single Session', 'per_session', 24.5),
      ];
      await open(
          t, const ChoosePackageScreen(coachId: 'c-ok', coachName: 'Olive'));
      expect(t.takeException(), isNull,
          reason: 'THE defect: the card threw in build');
      expect(find.text('Odd Monthly'), findsOneWidget);
      expect(find.text(r'$0/mo'), findsOneWidget,
          reason: 'the site\'s existing missing price (`?? 0`)');
      expect(find.text(r'$24.50/session'), findsOneWidget, reason: 'control');
      await t.tap(find.text('Single Session'));
      await t.pump(const Duration(milliseconds: 100));
      expect(find.text(r'Continue to payment · $24.50'), findsOneWidget,
          reason: 'control: a readable package\'s button is unchanged');
      // The button's label reads the chosen package's price too. (What the
      // button then DOES — `_save`'s checkout read — is not changed here.)
      await t.tap(find.text('Odd Monthly'));
      await t.pump(const Duration(milliseconds: 100));
      expect(t.takeException(), isNull,
          reason: 'the button label threw in build');
      expect(find.textContaining('NaN'), findsNothing);
      await close(t);
    });

    testWidgets(
        'Choose a package: a package priced 1e400 (Infinity) — it never '
        'reads "\$Infinity"', (t) async {
      server.reads['coach_packages'] = [
        _pkg('p-huge', 'Huge Monthly', 'monthly', _huge),
        _pkg('p-s', 'Single Session', 'per_session', 24.5),
      ];
      await open(
          t, const ChoosePackageScreen(coachId: 'c-ok', coachName: 'Olive'));
      expect(find.text('Huge Monthly'), findsOneWidget, reason: 'premise');
      expect(find.textContaining('Infinity'), findsNothing,
          reason: 'THE defect: printed "\$Infinity/mo"');
      expect(find.text(r'$0/mo'), findsOneWidget);
      await close(t);
    });

    testWidgets(
        'Choose a package: two packages of one kind, one priced "NaN" — the '
        'list is read and ordered, not "Couldn\'t load packages"', (t) async {
      server.reads['coach_packages'] = [
        _pkg('p-m', 'Monthly Coaching', 'monthly', 149.99),
        _pkg('p-nan', 'Odd Monthly', 'monthly', 'NaN'),
      ];
      await open(
          t, const ChoosePackageScreen(coachId: 'c-ok', coachName: 'Olive'));
      expect(t.takeException(), isNull);
      expect(find.textContaining("Couldn't load"), findsNothing,
          reason: 'THE defect: ordering the packages threw');
      expect(find.text('Monthly Coaching'), findsOneWidget);
      expect(find.text('Odd Monthly'), findsOneWidget);
      expect(find.text(r'$149.99/mo'), findsOneWidget);
      // Ordered as a no-price package: cheapest first.
      expect(t.getTopLeft(find.text('Odd Monthly')).dy,
          lessThan(t.getTopLeft(find.text('Monthly Coaching')).dy));
      await close(t);
    });

    testWidgets(
        'The coach\'s packages sheet: a package priced "NaN" — the sheet '
        'builds; that one shows the no-price amount', (t) async {
      server.reads['coach_packages'] = [
        _pkg('p-nan', 'Odd Monthly', 'monthly', 'NaN'),
        _pkg('p-s', 'Single Session', 'per_session', 24.5),
      ];
      await open(
          t,
          Builder(
              builder: (context) => Scaffold(
                  body: TextButton(
                      onPressed: () =>
                          showCoachPackagesSheet(context, 'c-ok', 'Olive'),
                      child: const Text('open')))));
      await t.tap(find.text('open'));
      for (var i = 0; i < 8; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(t.takeException(), isNull,
          reason: 'THE defect: the price label threw in build');
      expect(find.text('Odd Monthly'), findsOneWidget);
      expect(find.text(r'$0/mo'), findsOneWidget);
      expect(find.text(r'$24.50/session'), findsOneWidget, reason: 'control');
      await close(t);
    });

    testWidgets(
        'Manage Subscription: an unreadable relationship price — the row '
        'builds; an unreadable set price is no price (the rate stands in only '
        'for a missing one)',
        (t) async {
      Map<String, dynamic> rel(String id, String specialty, Object? custom,
              String first, Object? rate) =>
          {
            'id': id,
            'coach_id': 'c-$id',
            'status': 'active',
            'specialty': specialty,
            'monthly_price': custom,
            'coach': {
              'first_name': first,
              'last_name': 'Stone',
              'pricing_monthly': rate,
            },
          };
      await open(t, const ManageSubscriptionScreen(), myCoaches: [
        rel('r1', 'strength', 'NaN', 'Avery', 'Infinity'),
        // X3b · F2: the fallback is for a MISSING relationship price only
        // (fixture was 'NaN'; that case is the next test).
        rel('r2', 'mobility', null, 'Blake', 99),
        rel('r3', 'nutrition', 150, 'Casey', 99),
      ]);
      expect(t.takeException(), isNull,
          reason: 'THE defect: the row threw in build');
      for (final n in ['Avery Stone', 'Blake Stone', 'Casey Stone']) {
        expect(find.text(n), findsOneWidget, reason: n);
      }
      expect(find.text('Strength'), findsOneWidget,
          reason: 'neither price readable: no price, as with none set');
      expect(find.text(r'Mobility · $99/mo'), findsOneWidget,
          reason: 'no readable relationship price: the coach\'s rate, as '
              'with none set');
      expect(find.text(r'Nutrition · $150/mo'), findsOneWidget,
          reason: 'control');
      await close(t);
    });

    testWidgets(
        'X3b · F2: a relationship price that is SET but unreadable is no '
        'price — not the coach\'s profile rate (create-checkout keeps the set '
        'value too; it answers "Coach has no price set" only for "NaN" or '
        '"-Infinity", not "Infinity": owner item #31)', (t) async {
      Map<String, dynamic> rel(String id, String specialty, Object? custom,
              String first, Object? rate) =>
          {
            'id': id,
            'coach_id': 'c-$id',
            'status': 'active',
            'specialty': specialty,
            'monthly_price': custom,
            'coach': {
              'first_name': first,
              'last_name': 'Stone',
              'pricing_monthly': rate,
            },
          };
      await open(t, const ManageSubscriptionScreen(), myCoaches: [
        rel('r2', 'mobility', 'NaN', 'Blake', 99),
        rel('r4', 'strength', double.infinity, 'Dana', 120),
        rel('r5', 'nutrition', null, 'Eden', 75),
      ]);
      expect(t.takeException(), isNull);
      for (final n in ['Blake Stone', 'Dana Stone', 'Eden Stone']) {
        expect(find.text(n), findsOneWidget, reason: n);
      }
      expect(find.text('Mobility'), findsOneWidget,
          reason: 'THE defect: shown as the coach\'s rate (\$99/mo)');
      expect(find.text(r'Mobility · $99/mo'), findsNothing);
      expect(find.text('Strength'), findsOneWidget,
          reason: 'THE defect: 1e400 (Infinity) fell back to \$120/mo');
      expect(find.text(r'Strength · $120/mo'), findsNothing);
      expect(find.text(r'Nutrition · $75/mo'), findsOneWidget,
          reason: 'control: no relationship price, the coach\'s rate');
      expect(origins().toSet(), {'finiteNumberOrNull'});
      expect([for (final f in reported) '${f.error}'],
          everyElement(contains('coach_client_relationships.monthly_price r')),
          reason: 'only the relationship prices were unreadable, and the '
              'coach\'s rate was not read for them');
      await close(t);
    });

    testWidgets(
        'X3b · F4: a coach\'s unreadable rate is recorded with its table, '
        'column and row (finiteNumberOrNull\'s `what`)', (t) async {
      server.reads['coach_packages'] = const [];
      await open(t, const CoachMarketplaceScreen(),
          marketplace: [_coach('c-nan', 'Nadia', 'Nan', 'NaN')]);
      expect(find.text('Nadia Nan'), findsOneWidget, reason: 'premise');
      expect([for (final f in reported) '${f.error}'],
          everyElement(contains('public_profiles.pricing_monthly c-nan')));
      expect(reported, isNotEmpty);
      await close(t);
      reported.clear();
      await open(t, const ManageSubscriptionScreen(), myCoaches: [
        {
          'id': 'r6',
          'coach_id': 'c-r6',
          'status': 'active',
          'specialty': 'mobility',
          'monthly_price': null,
          'coach': {
            'first_name': 'Finn',
            'last_name': 'Stone',
            'pricing_monthly': 'NaN',
          },
        },
      ]);
      expect(find.text('Mobility'), findsOneWidget, reason: 'premise');
      expect([for (final f in reported) '${f.error}'],
          everyElement(contains('public_profiles.pricing_monthly c-r6')));
      expect(reported, isNotEmpty);
      await close(t);
    });
  });
}
