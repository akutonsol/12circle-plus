import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/coach_packages_screen.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 25 · W7 · NUM-X3-F9 (REVIEW_I4_X3 F9), the coach's own package
// list (coach_packages_screen.dart:193).
//
// `coach_packages.price` is an unconstrained numeric the coach writes, and
// PostgREST sends a stored NaN / ±Infinity as the JSON strings "NaN",
// "Infinity". `_PackageCard` read it `as num?` and threw in build, so the
// coach's own Coaching Packages list lost that card. It now reads it with
// finiteNumberOrNull (recorded): an unreadable price is the existing `?? 0`,
// as M24 NUM-01 made the client-side package cards ("$0/mo").
//
// NOT changed (OWNER, the M23-M22N1-F3 question): the package EDITOR's
// prefill (:308) and PackageService.getSessionTiers (whose only reader is the
// editor's tier prefill): reading an unreadable stored price as 0 there would
// let Save write 0 over it, or remove that tier.
//
// MOCKED: a signed-in Supabase (support/row_checking_postgrest.dart), the
// screen's other providers overridden as m17_price_labels_test does.
// HOW TO SEE IT FAIL: coach_packages_screen.dart from
// cplus-run/mission25/impl/W7/before/ (logs/NUM-X3-F9_before.log).

const _uid = '00000000-0000-4000-8000-0000000c3f09';

Map<String, Object?> _pkg(String id, String name, String type, Object? price) =>
    {
      'id': id,
      'coach_id': _uid,
      'name': name,
      'description': '',
      'price': price,
      'sessions': 1,
      'type': type,
      'active': true,
    };

void main() {
  late RowCheckingPostgrest server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  List<String> notFinite() => [
        for (final f in reported)
          if (f.origin == 'finiteNumberOrNull') f.error.toString()
      ];

  Future<void> open(WidgetTester t, List<Map<String, Object?>> pkgs) async {
    fitWindow(t, 860, 844 * 4, 1.0);
    server.reads['coach_packages'] = pkgs;
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, __) => const CoachPackagesScreen())
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
        coachConnectStatusProvider.overrideWith((ref) async => {
              'charges_enabled': true,
              'payouts_enabled': true,
              'details_submitted': true,
            }),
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

  for (final bad in ['NaN', 'Infinity']) {
    testWidgets(
        'THE defect: an own package priced "$bad" — its card builds, at the '
        'existing no-price \$0, recorded', (t) async {
      await open(t, [
        _pkg('p-odd', 'Odd Monthly', 'monthly', bad),
        _pkg('p-ok', 'Single Session', 'per_session', 24.5),
      ]);
      expect(t.takeException(), isNull,
          reason: 'NUM-X3-F9: "$bad" as num? threw in build '
              '(coach_packages_screen:193)');
      expect(find.text('Odd Monthly'), findsOneWidget);
      expect(find.text(r'$0/mo'), findsOneWidget);
      expect(find.text(r'$24.50/session'), findsOneWidget, reason: 'control');
      expect(notFinite(), contains(contains('coach_packages.price p-odd')));
      await close(t);
    });
  }

  testWidgets('CONTROL: readable prices are shown as before, nothing recorded',
      (t) async {
    await open(t, [
      _pkg('p-m', 'Monthly Coaching', 'monthly', 149.99),
      _pkg('p-ok', 'Single Session', 'per_session', 24.5),
    ]);
    expect(find.text(r'$149.99/mo'), findsOneWidget);
    expect(find.text(r'$24.50/session'), findsOneWidget);
    expect(reported, isEmpty);
    await close(t);
  });
}
