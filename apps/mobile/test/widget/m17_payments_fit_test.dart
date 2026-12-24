// Mission 17 · UX-61 · the plans, a member's subscription and the checkout
// result at every phone and text size.
//
// Upgrade and Manage Subscription were tested only at 320 dp, for overflow
// (plans_at_320dp_test); the checkout result page not at all. This runs each
// at 4 phones × 4 text sizes: no row overflows, no text is shrunk or cut.
//
// MOCKED: plan, subscriptions, coaches and membership are provider
// overrides; the signed-in client is the profile-read PostgREST's.
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:circle_fitness/features/payments/presentation/manage_subscription_screen.dart';
import 'package:circle_fitness/features/payments/presentation/payment_result_screen.dart';
import 'package:circle_fitness/features/payments/presentation/upgrade_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/profile_read_postgrest.dart';
import '../support/row_checking_postgrest.dart';

const _uid = '00000000-0000-4000-8000-0000000ux061';

void main() {
  late ProfileReadPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = ProfileReadPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() => server.reset());

  Future<void> open(WidgetTester t, Widget screen, ClientPlan plan) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        clientPlanProvider.overrideWith((ref) async => plan),
        mySubscriptionsProvider.overrideWith((ref) async => const []),
        myCoachesProvider.overrideWith((ref) async => const [
              {
                'coach_id': 'coach-a',
                'coach': {
                  'first_name': 'Alexandra',
                  'last_name': 'Johnson-Whitfield'
                },
              }
            ]),
        membershipTierProvider.overrideWith((ref) async => null),
        assignedCoachProvider.overrideWith((ref) async => null),
      ],
      child: MaterialApp(home: screen),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> unmount(WidgetTester t) async {
    await t.pump(const Duration(seconds: 3)); // the result page's refresh
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  }

  // Each surface, the plan it is opened on, and a text that says it is drawn.
  final screens = <String, (Widget Function(), ClientPlan, String)>{
    'Upgrade (self-guided)': (
      () => const UpgradeScreen(),
      ClientPlan.selfGuided,
      'Coach-Guided'
    ),
    'Upgrade (coach-guided)': (
      () => const UpgradeScreen(),
      ClientPlan.coachGuided,
      'Self-Guided'
    ),
    'Manage Subscription': (
      () => const ManageSubscriptionScreen(),
      ClientPlan.coachGuided,
      'Alexandra'
    ),
    'Checkout result (paid)': (
      () => const PaymentResultScreen(success: true),
      ClientPlan.coachGuided,
      'You’re all set!'
    ),
    'Checkout result (canceled)': (
      () => const PaymentResultScreen(success: false),
      ClientPlan.selfGuided,
      'Checkout canceled'
    ),
  };

  for (final MapEntry(key: name, value: (build, plan, premise))
      in screens.entries) {
    group(name, () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk or cut', (t) async {
            final seen = recordOverflows();
            // The plans are a lazy list, long at 3x: a tall window builds
            // every card.
            fitWindow(t, w, h * (name.startsWith('Upgrade') ? 20 : 4), s);
            await open(t, build(), plan);
            expect(find.textContaining(premise), findsWidgets,
                reason: 'premise: $name drawn');
            expect(overflowsIn(t, seen, find.byType(MaterialApp)), isEmpty,
                reason: 'THE defect: a row overflowed');
            expectTextNotShrunk(t, find.byType(MaterialApp), s);
            expectNoTextClipped(t, find.byType(MaterialApp));
            await unmount(t);
          });
        }
      }
    });
  }
  // Post-review R6 F1: "/mo" was made a second Flexible beside the price, and
  // a Row gives each flexible child an equal share whether it uses it or not,
  // so "$29" was held to half the price's room and broke mid-number at 1x on
  // 360 and 390 dp. Now the price and "/mo" are one paragraph, broken only
  // when the two do not fit together.
  for (final w in [360, 390, 430]) {
    testWidgets("$w dp at 1x: a plan's price is laid out whole", (t) async {
      fitWindow(t, w, fitPhones[w]! * 20, 1.0);
      await open(t, const UpgradeScreen(), ClientPlan.free);
      final prices = [
        for (final e in find.byType(RichText).evaluate())
          if ((e.renderObject! as RenderParagraph)
              .text
              .toPlainText()
              .startsWith(r'$29'))
            e.renderObject! as RenderParagraph
      ];
      expect(prices, hasLength(1), reason: 'premise: the Self-Guided price');
      final p = prices.single;
      expect(p.size.width,
          greaterThanOrEqualTo(p.getMaxIntrinsicWidth(double.infinity) - 0.5),
          reason: 'THE defect: "${p.text.toPlainText()}" broken at 1x');
      await unmount(t);
    });
  }
  // M18 · L-1 (lib review): the 3 : 2 split never stacks, so at large text
  // the price's 2/5 is narrower than "$29" and the figure was broken inside
  // the number ("$2" / "9/mo"), a money figure that can be misread. When the
  // price does not fit its share it now goes under the name, on the card's
  // whole width. (Ahem test font: wider than Inter, so the threshold here is
  // reached at lower scales than on a device.)
  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets('$w dp at ${s}x: no plan price figure is split', (t) async {
        fitWindow(t, w, h * 20, s);
        await open(t, const UpgradeScreen(), ClientPlan.free);
        final figure = RegExp(r'^\$\d+');
        final prices = [
          for (final e in find.byType(RichText).evaluate())
            if (RegExp(r'^\$\d+(/mo)?$').hasMatch(
                (e.renderObject! as RenderParagraph).text.toPlainText()))
              e.renderObject! as RenderParagraph
        ];
        expect(prices, hasLength(2), reason: r'premise: $29 and $59 drawn');
        for (final p in prices) {
          final text = p.text.toPlainText();
          final n = figure.firstMatch(text)!.end;
          final tops = p
              .getBoxesForSelection(
                  TextSelection(baseOffset: 0, extentOffset: n))
              .map((b) => b.top.round())
              .toSet();
          expect(tops, hasLength(1),
              reason: 'THE defect: "${text.substring(0, n)}" split over '
                  '${tops.length} lines');
        }
        await unmount(t);
      });
    }
  }
  // Post-review R7 O1: the committed card ends its header row with the price
  // (a Spacer before it); J12 made the price a loose Flexible, which sizes it
  // to its text and leaves the rest of its share empty on the right. At 1x
  // the price's last glyph ends at the row's right edge again.
  for (final w in [360, 390, 430]) {
    testWidgets("$w dp at 1x: a plan's price ends the card's header row",
        (t) async {
      fitWindow(t, w, fitPhones[w]! * 20, 1.0);
      await open(t, const UpgradeScreen(), ClientPlan.free);
      final found = [
        for (final e in find.byType(RichText).evaluate())
          if ((e.renderObject! as RenderParagraph)
              .text
              .toPlainText()
              .startsWith(r'$29'))
            e
      ];
      expect(found, hasLength(1), reason: 'premise: the Self-Guided price');
      final p = found.single.renderObject! as RenderParagraph;
      final text = p.text.toPlainText();
      final boxes = p.getBoxesForSelection(
          TextSelection(baseOffset: 0, extentOffset: text.length));
      expect(boxes, isNotEmpty, reason: 'premise: the price is laid out');
      final glyphsRight = p
          .localToGlobal(Offset(
              boxes.map((b) => b.right).reduce((a, b) => a > b ? a : b), 0))
          .dx;
      final row = find
          .ancestor(
              of: find.byWidget(found.single.widget),
              matching: find.byType(Row))
          .first;
      final rowRight = t.getRect(row).right;
      expect(glyphsRight, closeTo(rowRight, 0.5),
          reason:
              'THE defect: "$text" ends ${(rowRight - glyphsRight).toStringAsFixed(1)} dp '
              'short of its row\'s right edge');
      await unmount(t);
    });
  }
}
