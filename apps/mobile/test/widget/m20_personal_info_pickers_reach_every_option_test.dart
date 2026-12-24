import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// M20 · F-1 (found on the emulator in the M19 device run, D6/D7). Personal
// Info's Fitness Goal and Activity Level pickers laid their options out in a
// non-scrolling Column inside a default bottom sheet (capped at 9/16 of the
// screen). On a 411×914 dp phone the Fitness Goal sheet overflowed by 76 px
// at normal text size: "Improve Fitness" sat under the overflow stripes and
// "Sport Performance" was off the screen, so neither could be chosen. At the
// largest system font both sheets overflowed (277 px and 189 px).
//
// The fix keeps the sheet, its size and its rows, and lets the options
// scroll inside it. No option, word or order changes.
//
// HOW TO SEE IT FAIL: restore personal_info_screen.dart from
// cplus-run/mission20/before_copies/.

const _uid = '00000000-0000-4000-8000-0000000f2001';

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
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() => server.reset());

  // A phone: 411×914 dp (the emulator the defect was seen on).
  Future<void> open(WidgetTester t, double textScale) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(411, 914);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider.overrideWith((ref) async => _row),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      ],
      child: MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: const PersonalInfoScreen(),
      ),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  Future<void> openPicker(WidgetTester t, String row) async {
    await t.ensureVisible(find.text(row));
    await t.pumpAndSettle();
    await t.tap(find.text(row));
    await t.pumpAndSettle();
  }

  // Scroll the sheet's options until [label] is on screen, then choose it.
  Future<void> choose(WidgetTester t, String label) async {
    final sheet = find.byType(BottomSheet);
    final inSheet = find.descendant(of: sheet, matching: find.text(label));
    final scroller =
        find.descendant(of: sheet, matching: find.byType(Scrollable));
    expect(scroller, findsOneWidget,
        reason: 'the options must be able to scroll inside the sheet (where '
            'they did not fit, the ones below it could not be reached)');
    await t.scrollUntilVisible(inSheet, 60, scrollable: scroller);
    await t.pumpAndSettle();
    await t.tap(inSheet);
    await t.pumpAndSettle();
  }

  for (final scale in [1.0, 2.0]) {
    testWidgets(
        'Fitness Goal at text size $scale: every option can be reached and '
        'chosen, and the sheet does not overflow', (t) async {
      await open(t, scale);
      await openPicker(t, 'Fitness Goal');
      expect(t.takeException(), isNull,
          reason: 'THE defect: the option list overflowed the sheet');
      await choose(t, 'Sport Performance');
      expect(find.byType(BottomSheet), findsNothing,
          reason: 'choosing an option closes the sheet, as before');
      expect(find.text('Sport Performance'), findsOneWidget,
          reason: 'the last option is now the chosen goal');
      await close(t);
    });

    testWidgets(
        'Activity Level at text size $scale: every option can be reached '
        'and chosen, and the sheet does not overflow', (t) async {
      await open(t, scale);
      await openPicker(t, 'Activity Level');
      expect(t.takeException(), isNull,
          reason: 'THE defect: the option list overflowed the sheet');
      await choose(t, 'Extremely Active');
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.text('Extremely Active'), findsOneWidget,
          reason: 'the last option is now the chosen level');
      await close(t);
    });
  }
}
