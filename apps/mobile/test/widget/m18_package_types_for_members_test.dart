import 'package:circle_fitness/features/coach/presentation/choose_package_screen.dart';
import 'package:circle_fitness/features/coach/presentation/coach_packages_view_sheet.dart';
import 'package:circle_fitness/features/payments/data/payment_service.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/packages_server.dart';

// M18 · vendor/marketplace sweep VM-2. A coach can offer five package types
// (`coach_packages_screen.dart`): per_session, bulk, monthly, hybrid and
// consultation, and `create-checkout` bills monthly AND hybrid as a monthly
// subscription. The member's surfaces knew only the first three:
//   * Choose a package labelled Hybrid and Consultation with the raw type
//     ("hybrid", "consultation"), and priced a Hybrid "$399" with no "/mo" —
//     on its card and on the pay button ("Continue to payment · $399") for
//     what Stripe then starts as a $399 MONTHLY subscription (MNY-2: the pay
//     button names the amount charged);
//   * the packages sheet from Upgrade priced both "/session".
// Now both read the types, and which recur, as the coach's own screen does.
//
// HOW TO SEE IT FAIL: restore lib/features/coach/ from
// cplus-run/mission18/before_copies/vm2/.

class _Payments extends PaymentService {
  @override
  Future<bool> startCheckout(
          {required String kind,
          String? coachId,
          String? eventId,
          String? packageId,
          String? tier}) async =>
      true;
}

Map<String, Object?> _pkg(String id, String type, String name, num price,
        {int sessions = 0}) =>
    {
      'id': id,
      'coach_id': 'c1',
      'type': type,
      'name': name,
      'price': price,
      'sessions': sessions,
      'description': '',
      'active': true
    };

void main() {
  final server = PackagesServer();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initPackagesSupabase(server);
  });

  setUp(() async {
    server.reset();
    await Supabase.instance.client.auth.recoverSession(sessionFor(userA));
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> pumpApp(WidgetTester t, Widget app) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2600);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(overrides: [
      paymentServiceProvider.overrideWithValue(_Payments()),
      coachConnectStatusProvider.overrideWith(
          (ref) async => const {'connected': true, 'charges_enabled': true}),
    ], child: app));
    await settle(t);
  }

  Future<void> openChoose(WidgetTester t) {
    final router = GoRouter(initialLocation: '/choose', routes: [
      GoRoute(
          path: '/',
          builder: (_, __) => const Scaffold(body: Text('HOME')),
          routes: [
            GoRoute(
                path: 'choose',
                builder: (_, __) => const ChoosePackageScreen(
                    coachId: 'c1', coachName: 'Avery')),
          ]),
    ]);
    addTearDown(router.dispose);
    return pumpApp(t, MaterialApp.router(routerConfig: router));
  }

  Future<void> openSheet(WidgetTester t) async {
    await pumpApp(
        t,
        MaterialApp(
            home: Scaffold(
                body: Builder(
                    builder: (c) => TextButton(
                        onPressed: () =>
                            showCoachPackagesSheet(c, 'c1', 'Avery'),
                        child: const Text('open'))))));
    await t.tap(find.text('open'));
    await settle(t);
  }

  group('Choose a package', () {
    testWidgets('a Hybrid package is named, and priced and paid per month',
        (t) async {
      server.packages
          .add(_pkg('h1', 'hybrid', 'Hybrid Essentials', 399, sessions: 2));
      await openChoose(t);
      expect(find.text('hybrid'), findsNothing,
          reason: 'THE defect: the raw type is shown');
      expect(find.text('Hybrid Membership'), findsOneWidget);
      expect(find.text('\$399/mo'), findsOneWidget,
          reason: 'THE defect: a monthly-billed price without "/mo"');
      expect(find.text('2 sessions/mo included'), findsOneWidget);
      await t.tap(find.text('Hybrid Essentials'));
      await settle(t);
      expect(find.text('Continue to payment · \$399/mo'), findsOneWidget,
          reason: 'THE defect: the pay button hides that it recurs');
    });

    testWidgets('a Consultation is named, and is not per month', (t) async {
      server.packages.add(_pkg('c1p', 'consultation', 'Intro Call', 49));
      await openChoose(t);
      expect(find.text('consultation'), findsNothing);
      expect(find.text('Consultation'), findsOneWidget);
      expect(find.text('\$49'), findsOneWidget);
      await t.tap(find.text('Intro Call'));
      await settle(t);
      expect(find.text('Continue to payment · \$49'), findsOneWidget);
    });

    testWidgets('control: Monthly, Per Session and Package read as before',
        (t) async {
      server.packages.addAll([
        _pkg('m1', 'monthly', 'Premium', 149),
        _pkg('s1', 'per_session', 'Drop In', 30),
        _pkg('b1', 'bulk', 'Ten Pack', 250, sessions: 10),
      ]);
      await openChoose(t);
      expect(find.text('Monthly Plan'), findsOneWidget);
      expect(find.text('Per Session'), findsOneWidget);
      expect(find.text('Session Package'), findsOneWidget);
      expect(find.text('\$149/mo'), findsOneWidget);
      expect(find.text('\$30/session'), findsOneWidget);
      expect(find.text('\$250'), findsOneWidget);
    });
  });

  group('packages sheet (Upgrade)', () {
    testWidgets('Hybrid reads per month, Consultation not per session',
        (t) async {
      server.packages.addAll([
        _pkg('h1', 'hybrid', 'Hybrid Essentials', 399, sessions: 2),
        _pkg('c1p', 'consultation', 'Intro Call', 49),
      ]);
      await openSheet(t);
      expect(find.textContaining('\$399/session'), findsNothing,
          reason: 'THE defect: a monthly subscription priced per session');
      expect(find.textContaining('\$399/mo'), findsOneWidget);
      expect(find.textContaining('\$49/session'), findsNothing);
      expect(find.text('\$49'), findsOneWidget);
    });

    testWidgets('control: Monthly, Per Session and Package as before',
        (t) async {
      server.packages.addAll([
        _pkg('m1', 'monthly', 'Premium', 149),
        _pkg('s1', 'per_session', 'Drop In', 30),
        _pkg('b1', 'bulk', 'Ten Pack', 250, sessions: 10),
      ]);
      await openSheet(t);
      expect(find.text('\$149/mo'), findsOneWidget);
      expect(find.text('\$30/session'), findsOneWidget);
      expect(find.text('\$250 · 10 sessions'), findsOneWidget);
    });
  });
}
