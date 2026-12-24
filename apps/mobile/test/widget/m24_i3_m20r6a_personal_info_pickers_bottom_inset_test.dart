import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 24 · Item 3 · batch FIKD · M20-R6a (M20 independent review #6):
// Personal Info's Fitness Goal and Activity Level pickers on a phone with a
// bottom inset (a home indicator, a gesture bar).
//
// Each sheet pads its bottom by the screen's bottom inset (+ 20 dp)
// (personal_info_screen.dart `_showPicker` and `_showActivityPicker`), so
// the last option can be scrolled clear of the system's bottom area. The
// M20 test (m20_personal_info_pickers_reach_every_option_test.dart) runs
// with no inset, so it never exercised that padding. Here the inset is
// 34 dp, and the last option, scrolled to the end, sits above it.
//
// Test-only: it passes on the current code; the mutant it kills (the inset
// dropped from the padding) is in notes.md. MOCKED (the M20 file's harness).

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

const _inset = 34.0;
const _screen = Size(411, 914);

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() => server.reset());

  Future<void> open(WidgetTester t, double textScale) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = _screen
      ..padding = const FakeViewPadding(bottom: _inset)
      ..viewPadding = const FakeViewPadding(bottom: _inset);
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

  for (final scale in [1.0, 2.0]) {
    for (final (row, last) in [
      ('Fitness Goal', 'Sport Performance'),
      ('Activity Level', 'Extremely Active'),
    ]) {
      testWidgets(
          '$row at text size $scale, with a $_inset dp bottom inset: the '
          'last option scrolls clear of the inset, and can be chosen',
          (t) async {
        await open(t, scale);
        expect(
            MediaQuery.of(t.element(find.byType(PersonalInfoScreen)))
                .padding
                .bottom,
            _inset,
            reason: 'premise: the screen has the inset');
        await t.ensureVisible(find.text(row));
        await t.pumpAndSettle();
        await t.tap(find.text(row));
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
        final sheet = find.byType(BottomSheet);
        final option = find.descendant(of: sheet, matching: find.text(last));
        final scroller =
            find.descendant(of: sheet, matching: find.byType(Scrollable));
        expect(scroller, findsOneWidget, reason: 'premise: M20 F-1');
        // To the very end of the options.
        await t.scrollUntilVisible(option, 60, scrollable: scroller);
        await t.drag(scroller, const Offset(0, -2000));
        await t.pumpAndSettle();
        final tile = t.getRect(
            find.ancestor(of: option, matching: find.byType(Container)).first);
        expect(tile.bottom, lessThanOrEqualTo(_screen.height - _inset),
            reason: 'the last option is not under the system\'s bottom inset');
        await t.tap(option);
        await t.pumpAndSettle();
        expect(find.byType(BottomSheet), findsNothing,
            reason: 'choosing it closes the sheet, as before');
        expect(find.text(last), findsOneWidget);
        await close(t);
      });
    }
  }
}
