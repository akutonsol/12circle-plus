import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:circle_fitness/features/payments/presentation/coach_payments_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

// Mission 23 · P3 · B-13 (category-1 part only): the coach's revenue figures
// were rounded to whole dollars.
//
// CoachPaymentsScreen's REVENUE section formatted every money figure with
// `toStringAsFixed(0)`: lifetime revenue of $49.50 read "$50", a $24.99
// month "$25". The app's money text is `dollarText` (M17 · MNY-2): whole
// dollars as "$249", anything else to the cent. Only the formatting changes
// here; the labels ("Lifetime", "Active packages", …) and the commission
// sentence are owner copy and are left as they are.
//
// MOCKED: the revenue, balance and Connect status providers (a coach whose
// figures have been read); a signed-in Supabase whose server answers nothing
// else (support/row_checking_postgrest.dart).

const _uid = '00000000-0000-4000-8000-0000000b0013';

Future<void> _show(WidgetTester t,
    {required Map<String, double> revenue,
    required Map<String, dynamic> balance}) async {
  t.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(900, 3000);
  addTearDown(t.view.reset);
  await t.pumpWidget(ProviderScope(
    overrides: [
      coachConnectStatusProvider.overrideWith((ref) async => {
            'connected': true,
            'charges_enabled': true,
            'payouts_enabled': true
          }),
      coachRevenueProvider.overrideWith((ref) async => revenue),
      coachBalanceProvider.overrideWith((ref) async => balance),
    ],
    child: const MaterialApp(home: CoachPaymentsScreen()),
  ));
  for (var i = 0; i < 10; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

/// The figure shown above [label] in its metric tile.
String _figure(WidgetTester t, String label) {
  final tile =
      find.ancestor(of: find.text(label), matching: find.byType(Column)).first;
  final texts = t
      .widgetList<Text>(find.descendant(of: tile, matching: find.byType(Text)))
      .map((w) => w.data)
      .toList();
  expect(texts.length, 2, reason: 'premise: one figure and its label');
  expect(texts.last, label);
  return texts.first!;
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  testWidgets('money figures with cents are shown to the cent', (t) async {
    await _show(t, revenue: {
      'monthly': 24.99,
      'lifetime': 49.5,
      'marketplace': 10.25,
      'direct': 39.25,
      'active_subscribers': 3,
      'active_packages': 2,
    }, balance: {
      'pending': 1999, // cents
      'paid': 4550,
    });
    expect(_figure(t, 'This month'), r'$24.99');
    expect(_figure(t, 'Lifetime'), r'$49.50',
        reason: r'THE defect: $49.50 was shown as "$50"');
    expect(_figure(t, 'Marketplace'), r'$10.25');
    expect(_figure(t, 'Direct'), r'$39.25');
    expect(_figure(t, 'Pending payouts'), r'$19.99');
    expect(_figure(t, 'Completed payouts'), r'$45.50');
    expect(_figure(t, 'Active subscribers'), '3', reason: 'a count, unchanged');
    expect(_figure(t, 'Active packages'), '2', reason: 'a count, unchanged');
    expect(t.takeException(), isNull);
  });

  testWidgets('control: whole dollars stay whole, and zero is "\$0"',
      (t) async {
    await _show(t, revenue: {
      'monthly': 0,
      'lifetime': 249,
      'marketplace': 100,
      'direct': 149,
      'active_subscribers': 0,
      'active_packages': 0,
    }, balance: {
      'pending': 0,
      'paid': 24900,
    });
    expect(_figure(t, 'This month'), r'$0');
    expect(_figure(t, 'Lifetime'), r'$249');
    expect(_figure(t, 'Marketplace'), r'$100');
    expect(_figure(t, 'Direct'), r'$149');
    expect(_figure(t, 'Pending payouts'), r'$0');
    expect(_figure(t, 'Completed payouts'), r'$249');
    expect(t.takeException(), isNull);
  });

  // M23 review FIX_REVIEW_P3_CL N-1: the revenue figures are sums of
  // cents / 100 as doubles, so a whole-dollar total can arrive a hair under
  // the dollar (304299 cents summed as doubles gives 3042.9999999999995).
  testWidgets('a whole-dollar total that arrives as a double sum stays whole',
      (t) async {
    await _show(t, revenue: {
      'monthly': 0.1 + 0.2,
      'lifetime': 3042.9999999999995,
      'marketplace': 100,
      'direct': 149,
      'active_subscribers': 0,
      'active_packages': 0,
    }, balance: {
      'pending': 0,
      'paid': 24900,
    });
    expect(3042.9999999999995 == 3043, isFalse, reason: 'premise');
    expect(_figure(t, 'Lifetime'), r'$3043');
    expect(_figure(t, 'This month'), r'$0.30');
    expect(t.takeException(), isNull);
  });
}
