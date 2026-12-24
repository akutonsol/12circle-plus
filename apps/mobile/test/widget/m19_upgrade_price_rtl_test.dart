import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:circle_fitness/features/payments/presentation/upgrade_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/profile_read_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// Mission 19 · RV-REST L-5 (M18 lib review) · a plan's price in a
// right-to-left layout.
//
// UX-61 made "$29" and "/mo" one paragraph (one baseline; it wraps as a
// whole). In a right-to-left layout that paragraph's base direction is RTL,
// and by the Unicode bidi rules "$29" and "mo" are raised above the "/": it
// read "mo/$29". The app declares no right-to-left locale today, so this was
// latent. The paragraph is now laid out left to right (a price reads the same
// way in any language) and still ends the card on the outer edge (the left,
// in RTL), as UX-61 and M18 L-1 placed it.
//
// MOCKED: as plans_at_320dp_test (a signed-in fake; plan providers).
// HOW TO SEE IT FAIL: upgrade_screen.dart from
// cplus-run/mission19/before_copies/rvrest/.

const _uid = '00000000-0000-4000-8000-000000019b05';

void main() {
  late ProfileReadPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = ProfileReadPostgrest(_uid);
    await initSignedInSupabase(server);
  });
  setUp(() => server.reset());

  /// "$29/mo" on the Upgrade screen in [direction]: where "$29" and "/mo"
  /// are drawn, and the paragraph's width.
  Future<({TextBox price, TextBox cadence, double width})> drawn(
      WidgetTester t, TextDirection direction) async {
    await t.binding.setSurfaceSize(const Size(400, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.coachGuided),
        mySubscriptionsProvider.overrideWith((ref) async => const []),
        myCoachesProvider.overrideWith((ref) async => const []),
        membershipTierProvider.overrideWith((ref) async => null),
        assignedCoachProvider.overrideWith((ref) async => null),
      ],
      child: MaterialApp(
        home: const UpgradeScreen(),
        builder: (context, child) =>
            Directionality(textDirection: direction, child: child!),
      ),
    ));
    await t.pumpAndSettle();
    final paragraph = find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText() == r'$29/mo');
    expect(paragraph, findsOneWidget, reason: r'premise: the $29 plan');
    final rp = t.renderObject<RenderParagraph>(paragraph);
    TextBox box(int from, int to) => rp
        .getBoxesForSelection(TextSelection(baseOffset: from, extentOffset: to))
        .reduce((a, b) => TextBox.fromLTRBD(
            a.left < b.left ? a.left : b.left,
            a.top,
            a.right > b.right ? a.right : b.right,
            a.bottom,
            a.direction));
    final r = (price: box(0, 3), cadence: box(3, 6), width: rp.size.width);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
    return r;
  }

  testWidgets(r'right to left: "$29" still reads before "/mo"', (t) async {
    final d = await drawn(t, TextDirection.rtl);
    expect(d.price.left, lessThan(d.cadence.left),
        reason: 'THE defect: the bidi order drew "mo/\$29"');
    expect(d.price.left, closeTo(0, 0.5),
        reason: 'the price still ends the card on its outer (left) edge');
  });

  testWidgets(r'control: left to right reads "$29/mo", ending on the right',
      (t) async {
    final d = await drawn(t, TextDirection.ltr);
    expect(d.price.left, lessThan(d.cadence.left));
    expect(d.cadence.right, closeTo(d.width, 0.5));
  });
}
