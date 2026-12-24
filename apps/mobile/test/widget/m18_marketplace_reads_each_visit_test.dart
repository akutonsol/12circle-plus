import 'package:circle_fitness/features/coach/presentation/choose_package_screen.dart';
import 'package:circle_fitness/features/coach/presentation/coach_marketplace_screen.dart';
import 'package:circle_fitness/features/payments/data/payment_service.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/packages_server.dart';

// M18 · vendor/marketplace sweep VM-9. A coach's packages
// (`coachPackagesProvider`) and the marketplace's coach list
// (`coachMarketplaceProvider`) were kept for the whole app session, with no
// pull-to-refresh: a member who came back to a coach later in the day was
// shown the morning's price — on the card and on "Continue to payment ·
// $149/mo" — while `create-checkout` charged the row's new price (MNY-2: the
// pay button names the amount charged). Both are now read on each visit, as
// the relationship status in the same file already is ("read on each visit.
// Kept for the session, it went stale").
//
// HOW TO SEE IT FAIL: restore lib/features/coach/ from
// cplus-run/mission18/before_copies/vm9/.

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

Map<String, Object?> _pkg(num price) => {
      'id': 'p1',
      'coach_id': 'c1',
      'type': 'monthly',
      'name': 'Premium',
      'price': price,
      'sessions': 0,
      'description': '',
      'active': true
    };

Map<String, Object?> _coach(String id, String name) => {
      'id': id,
      'first_name': name,
      'last_name': 'Stone',
      'specialties': <String>[],
      'rating_avg': 4.8,
      'review_count': 3,
      'pricing_monthly': 0,
      'years_experience': 5,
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
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  late GoRouter router;

  Future<void> mount(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2600);
    addTearDown(t.view.reset);
    router = GoRouter(routes: [
      GoRoute(
          path: '/',
          builder: (_, __) => const Scaffold(body: Text('HOME')),
          routes: [
            GoRoute(
                path: 'choose',
                builder: (_, __) => const ChoosePackageScreen(
                    coachId: 'c1', coachName: 'Avery')),
            GoRoute(
                path: 'market',
                builder: (_, __) => const CoachMarketplaceScreen()),
          ]),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(overrides: [
      paymentServiceProvider.overrideWithValue(_Payments()),
      coachConnectStatusProvider.overrideWith(
          (ref) async => const {'connected': true, 'charges_enabled': true}),
    ], child: MaterialApp.router(routerConfig: router)));
    await settle(t);
  }

  Future<void> visit(WidgetTester t, String where) async {
    router.push(where);
    await settle(t);
  }

  Future<void> leave(WidgetTester t) async {
    router.pop();
    await settle(t);
    expect(find.text('HOME'), findsOneWidget, reason: 'premise: left');
  }

  testWidgets(
      'Choose a package: a price changed since the last visit is the '
      'one shown and paid', (t) async {
    server.packages.add(_pkg(149));
    await mount(t);
    await visit(t, '/choose');
    expect(find.text(r'$149/mo'), findsOneWidget, reason: 'premise');
    await leave(t);

    server.packages
      ..clear()
      ..add(_pkg(199));
    await visit(t, '/choose');
    expect(server.readsOf('coach_packages'), 2,
        reason: 'THE defect: the morning read is drawn, nothing asked');
    expect(find.text(r'$199/mo'), findsOneWidget,
        reason: 'THE defect: the old price on the card');
    await t.tap(find.text('Premium'));
    await settle(t);
    expect(find.text(r'Continue to payment · $199/mo'), findsOneWidget,
        reason: 'THE defect: the pay button names the old price');
  });

  testWidgets('the marketplace lists a coach who joined since the last visit',
      (t) async {
    server.coaches = [_coach('c1', 'Avery')];
    await mount(t);
    await visit(t, '/market');
    expect(find.text('Avery Stone'), findsOneWidget, reason: 'premise');
    await leave(t);

    server.coaches = [_coach('c1', 'Avery'), _coach('c2', 'Blake')];
    await visit(t, '/market');
    expect(find.text('Blake Stone'), findsOneWidget,
        reason: 'THE defect: the list is the first visit\'s');
  });

  testWidgets(
      'review S11-3: a coach card scrolled away and back is not read again',
      (t) async {
    // Each card's price line reads that coach's packages. Within one visit a
    // card scrolled out of view and back keeps what it read: re-reading it
    // re-drew the card at its loading height and the list jumped.
    server.coaches = [for (var i = 0; i < 14; i++) _coach('c$i', 'Coach$i')];
    server.packages.add(_pkg(149));
    await mount(t);
    t.view.physicalSize = const Size(900, 900);
    await visit(t, '/market');
    expect(find.text('Coach0 Stone'), findsOneWidget, reason: 'premise');
    // The coach list (the search field and chip strip scroll sideways).
    final list = find
        .byWidgetPredicate((w) =>
            w is Scrollable &&
            axisDirectionToAxis(w.axisDirection) == Axis.vertical)
        .last;
    await t.dragUntilVisible(
        find.text('Coach13 Stone'), list, const Offset(0, -300));
    await settle(t);
    expect(find.text('Coach0 Stone'), findsNothing,
        reason: 'premise: the first card is out of view');
    final afterDown = server.readsOf('coach_packages');
    await t.dragUntilVisible(
        find.text('Coach0 Stone'), list, const Offset(0, 300));
    await settle(t);
    expect(server.readsOf('coach_packages'), afterDown,
        reason: 'S11-3: a card coming back into view read its packages again');
  });

  testWidgets(
      'review S11-3: Choose opened over the marketplace reads the coach\'s '
      'packages afresh, without an error', (t) async {
    server.coaches = [_coach('c1', 'Avery')];
    server.packages.add(_pkg(149));
    await mount(t);
    await visit(t, '/market');
    expect(find.text('Avery Stone'), findsOneWidget, reason: 'premise');
    final before = server.readsOf('coach_packages');
    server.packages
      ..clear()
      ..add(_pkg(199));
    await visit(t, '/choose');
    expect(t.takeException(), isNull);
    expect(server.readsOf('coach_packages'), greaterThan(before),
        reason: 'the packages are read on this visit');
    expect(find.text(r'$199/mo'), findsOneWidget,
        reason: 'the price changed since the marketplace read it');
  });

  testWidgets(
      'review S11-3: a marketplace card shows a price changed since the last '
      'visit', (t) async {
    server.coaches = [_coach('c1', 'Avery')];
    server.packages.add(_pkg(149));
    await mount(t);
    await visit(t, '/market');
    expect(find.text(r'Monthly from $149/mo'), findsOneWidget,
        reason: 'premise');
    await leave(t);

    server.packages
      ..clear()
      ..add(_pkg(199));
    await visit(t, '/market');
    expect(find.text(r'Monthly from $199/mo'), findsOneWidget,
        reason: 'the card kept the first visit\'s price');
  });

  testWidgets(
      'review S12-2: back from View Packages, the card shows the price Choose '
      'showed', (t) async {
    server.coaches = [_coach('c1', 'Avery')];
    server.packages.add(_pkg(149));
    await mount(t);
    await visit(t, '/market');
    expect(find.text(r'Monthly from $149/mo'), findsOneWidget,
        reason: 'premise');

    server.packages
      ..clear()
      ..add(_pkg(199));
    await t.tap(find.text('View Packages'));
    await settle(t);
    expect(find.text(r'$199/mo'), findsOneWidget,
        reason: 'premise: Choose read the new price');
    Navigator.of(t.element(find.byType(ChoosePackageScreen))).pop();
    await settle(t);
    expect(t.takeException(), isNull);
    expect(find.text(r'Monthly from $199/mo'), findsOneWidget,
        reason: 'S12-2: the card kept the price Choose had just replaced');
  });

  testWidgets('control: one visit reads its packages once', (t) async {
    server.packages.add(_pkg(149));
    await mount(t);
    await visit(t, '/choose');
    await t.tap(find.text('Premium'));
    await settle(t);
    expect(server.readsOf('coach_packages'), 1);
  });
}
