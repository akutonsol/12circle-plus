// Mission 19 device run · D5, D6 (Personal Info) and D7 (Upgrade, Personal
// Info) on the emulator, with the app's real font and the device's own
// accessibility bridge and font size.
//
//   D5  L-5: "$29/mo" in a right-to-left layout reads "$29" then "/mo", on
//       the card's outer (left) edge. Flutter does not follow Android's
//       "Force RTL" developer option (the app declares no RTL locale), so the
//       layout is made right to left in the app, as the host test does.
//   D6  SA-3: Personal Info's rows and picker options are buttons, the chosen
//       option is selected. The driver saves the Android accessibility tree
//       (`uiautomator dump`), which is what TalkBack reads.
//   D7  the same screens at the system font size 2.0 (`settings put system
//       font_scale 2.0`, Android's largest): no overflow, screenshots.
//
// No backend: a signed-in fake session on an unroutable address
// (test/support/row_checking_postgrest.dart); the screens' providers are
// overridden as in the host tests. Driven by cplus-run/mission19/device/
// drive.sh.

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/core/theme/twelve_circle_theme.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:circle_fitness/features/payments/presentation/upgrade_screen.dart';
import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../test/support/profile_read_postgrest.dart';
import '../test/support/row_checking_postgrest.dart';
import 'm19_device_support.dart';

const _uid = '00000000-0000-4000-8000-0000000d0605';

final _row = {
  'id': _uid,
  'role': 'client',
  'first_name': 'Jordan',
  'last_name': 'Lee',
  'gender': 'Female',
  'height_cm': 172,
  'weight_kg': 82.5,
  'weight_goal_kg': 78.0,
  'training_days_per_week': 4,
  'unit_preference': 'metric',
  'onboarding_complete': true,
  'fitness_goal': 'build_muscle',
  'activity_level': 'lightly_active',
};

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late ProfileReadPostgrest server;

  setUpAll(() async {
    server = ProfileReadPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  Future<void> upgrade(WidgetTester t, TextDirection direction) async {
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
        theme: TwelveCircleTheme.theme,
        home: const UpgradeScreen(),
        builder: (context, child) =>
            Directionality(textDirection: direction, child: child!),
      ),
    ));
    await realFonts(t);
    await waitFor(t, () => _price.evaluate().isNotEmpty,
        timeout: const Duration(seconds: 20));
  }

  Future<void> personalInfo(WidgetTester t) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider.overrideWith((ref) async => _row),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      ],
      child: MaterialApp(
          theme: TwelveCircleTheme.theme, home: const PersonalInfoScreen()),
    ));
    await realFonts(t);
    await waitFor(t, () => shown('Fitness Goal'),
        timeout: const Duration(seconds: 20));
  }

  /// Where "$29" and "/mo" are drawn on the device, with the real font.
  void priceOrder(WidgetTester t, String tag) {
    final rp = t.renderObject<RenderParagraph>(_price);
    TextBox box(int from, int to) => rp
        .getBoxesForSelection(TextSelection(baseOffset: from, extentOffset: to))
        .reduce((a, b) => TextBox.fromLTRBD(
            a.left < b.left ? a.left : b.left,
            a.top,
            a.right > b.right ? a.right : b.right,
            a.bottom,
            a.direction));
    final price = box(0, 3), cadence = box(3, 6);
    final card = t.getRect(_price);
    mark('STATE $tag price.left=${price.left.toStringAsFixed(1)} '
        'cadence.left=${cadence.left.toStringAsFixed(1)} '
        'reads-price-first=${price.left < cadence.left} '
        'paragraph=${card.left.toStringAsFixed(1)}..'
        '${card.right.toStringAsFixed(1)} width=${rp.size.width}');
  }

  /// Scrolls [text] into view: on a phone the Training Goals rows are below
  /// the fold (the host test's window was 3000px tall).
  Future<void> into(WidgetTester t, String text) async {
    await t.ensureVisible(find.text(text).first);
    await t.pump(const Duration(milliseconds: 500));
  }

  Future<void> pickers(WidgetTester t, String prefix) async {
    await into(t, 'Fitness Goal');
    semantics(t, '$prefix row Fitness Goal', find.text('Fitness Goal'));
    semantics(t, '$prefix row Activity Level', find.text('Activity Level'));
    semantics(t, '$prefix row Date of Birth', find.text('Date of Birth'));
    await ready(t, '${prefix}_personal_info_rows');

    await into(t, 'Fitness Goal');
    await t.tap(find.text('Fitness Goal'));
    await waitFor(t, () => find.text('Lose Fat').evaluate().isNotEmpty);
    await t.pump(const Duration(milliseconds: 600));
    semantics(t, '$prefix option Build Muscle (chosen)',
        find.text('Build Muscle').last);
    semantics(t, '$prefix option Lose Fat', find.text('Lose Fat'));
    await ready(t, '${prefix}_fitness_goal_picker');
    Navigator.of(t.element(find.text('Lose Fat'))).pop();
    await t.pump(const Duration(milliseconds: 600));

    await into(t, 'Activity Level');
    await t.tap(find.text('Activity Level'));
    await waitFor(t, () => find.text('Sedentary').evaluate().isNotEmpty);
    await t.pump(const Duration(milliseconds: 600));
    semantics(t, '$prefix option Lightly Active (chosen)',
        find.text('Lightly Active').last);
    semantics(t, '$prefix option Sedentary', find.text('Sedentary'));
    await ready(t, '${prefix}_activity_level_picker');
    Navigator.of(t.element(find.text('Sedentary'))).pop();
    await t.pump(const Duration(milliseconds: 600));
  }

  testWidgets('D5: "\$29/mo" in a right-to-left layout', (t) async {
    final overflows = watchOverflows('upgrade');
    final h = t.ensureSemantics();
    await upgrade(t, TextDirection.rtl);
    await t.ensureVisible(_price);
    await t.pump(const Duration(milliseconds: 400));
    priceOrder(t, 'd5_rtl');
    await ready(t, 'd5_upgrade_rtl');
    await upgrade(t, TextDirection.ltr);
    await t.ensureVisible(_price);
    await t.pump(const Duration(milliseconds: 400));
    priceOrder(t, 'd5_ltr_control');
    await ready(t, 'd5_upgrade_ltr_control');
    mark('STATE d5 overflows=${overflows.length}');
    h.dispose();
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('D6: Personal Info rows and pickers on the device', (t) async {
    final overflows = watchOverflows('personal_info');
    final h = t.ensureSemantics();
    await personalInfo(t);
    await pickers(t, 'd6');
    mark('STATE d6 overflows=${overflows.length}');
    h.dispose();
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('D7: Personal Info and Upgrade at the largest system font',
      (t) async {
    final overflows = watchOverflows('d7');
    final h = t.ensureSemantics();
    try {
      await systemFontScale(t, 2.0);
      await personalInfo(t);
      await pickers(t, 'd7');
      // A new ProviderScope with other overrides: unmount the old one first.
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 1));
      await upgrade(t, TextDirection.ltr);
      await ready(t, 'd7_upgrade_top');
      await t.ensureVisible(_price);
      await t.pump(const Duration(milliseconds: 400));
      await ready(t, 'd7_upgrade_price');
      mark('STATE d7 overflows=${overflows.length}');
    } finally {
      await systemFontScale(t, 1.0);
      h.dispose();
      await t.pumpWidget(const SizedBox());
    }
  });
}

final _price = find.byWidgetPredicate(
    (w) => w is RichText && w.text.toPlainText() == r'$29/mo');
