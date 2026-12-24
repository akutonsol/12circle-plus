import 'package:circle_fitness/features/coach/presentation/choose_package_screen.dart';
import 'package:circle_fitness/features/coach/presentation/coach_marketplace_screen.dart';
import 'package:circle_fitness/features/payments/data/payment_service.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/packages_server.dart';

// M18 · vendor/marketplace sweep VM-7. Choices drawn only by colour were
// silent to a screen reader: Choose a package's training-day chips ("Mon"
// read the same chosen or not — and saving replaces the whole schedule) and
// its package cards (an unlabelled check icon), and the marketplace's
// specialty filter. None was announced as a button. M18 fixed the class on
// the sign-up role chips (OA125) and the bottom bar (A11Y) with
// `Semantics(button, selected)`; nothing drawn changes.
//
// HOW TO SEE IT FAIL: restore lib/features/coach/presentation/ from
// cplus-run/mission18/before_copies/vm7/.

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

Map<String, Object?> _pkg(String id, String name) => {
      'id': id,
      'coach_id': 'c1',
      'type': 'monthly',
      'name': name,
      'price': 99,
      'sessions': 0,
      'description': '',
      'active': true
    };

Map<String, Object?> _coach(String id, String name, List<String> specialties) =>
    {
      'id': id,
      'first_name': name,
      'last_name': 'Stone',
      'specialties': specialties,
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

  Future<void> semanticsTap(WidgetTester t, Finder f) async {
    final node = t.getSemantics(f);
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await settle(t);
  }

  group('Choose a package', () {
    setUp(() {
      server.packages.addAll([_pkg('p1', 'Premium'), _pkg('p2', 'Starter')]);
      server.schedules[userA] = {
        'client_id': userA,
        'coach_id': 'c1',
        'package_id': 'p1',
        'days': ['monday', 'wednesday'],
        'session_time': '07:00',
      };
    });

    testWidgets('each training day is a button that says whether it is chosen',
        (t) async {
      await openChoose(t);
      expect(t.getSemantics(find.text('Mon')),
          isSemantics(isButton: true, hasSelectedState: true, isSelected: true),
          reason: 'THE defect: "Mon" said the same chosen or not');
      expect(
          t.getSemantics(find.text('Tue')),
          isSemantics(
              isButton: true, hasSelectedState: true, isSelected: false));
      await semanticsTap(t, find.text('Tue'));
      expect(t.getSemantics(find.text('Tue')),
          isSemantics(isButton: true, hasSelectedState: true, isSelected: true),
          reason: 'a screen-reader tap chooses it');
    });

    testWidgets('each package card says whether it is the one chosen',
        (t) async {
      await openChoose(t);
      expect(t.getSemantics(find.text('Premium')),
          isSemantics(isButton: true, hasSelectedState: true, isSelected: true),
          reason: 'THE defect: only an unlabelled check icon said so');
      expect(
          t.getSemantics(find.text('Starter')),
          isSemantics(
              isButton: true, hasSelectedState: true, isSelected: false));
      await semanticsTap(t, find.text('Starter'));
      expect(
          t.getSemantics(find.text('Starter')),
          isSemantics(
              isButton: true, hasSelectedState: true, isSelected: true));
      expect(
          t.getSemantics(find.text('Premium')),
          isSemantics(
              isButton: true, hasSelectedState: true, isSelected: false));
    });
  });

  group('marketplace', () {
    testWidgets('the specialty filter says which one is on', (t) async {
      server.coaches = [
        _coach('c1', 'Avery', ['Strength']),
        _coach('c2', 'Blake', ['Yoga']),
      ];
      await pumpApp(t, const MaterialApp(home: CoachMarketplaceScreen()));
      final all = find.text('All');
      final yoga = find.descendant(
          of: find.byType(ListView).first, matching: find.text('Yoga'));
      expect(t.getSemantics(all),
          isSemantics(isButton: true, hasSelectedState: true, isSelected: true),
          reason: 'THE defect: no selected state, no button');
      expect(
          t.getSemantics(yoga.first),
          isSemantics(
              isButton: true, hasSelectedState: true, isSelected: false));
      await semanticsTap(t, yoga.first);
      expect(
          t.getSemantics(all),
          isSemantics(
              isButton: true, hasSelectedState: true, isSelected: false));
      expect(find.text('Avery Stone'), findsNothing,
          reason: 'control: the filter applied');
    });
  });
}
