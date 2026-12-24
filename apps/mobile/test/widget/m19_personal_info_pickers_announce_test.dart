import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// M19 · SA-3 (rest). Personal Info's two pickers showed the current choice by
// a check icon only, and their options were bare GestureDetectors: a
// screen-reader user heard "Build Muscle", "Lose Fat" with no button role
// and no selected state. The rows that open them ("Fitness Goal",
// "Activity Level", …) read as plain text. The house wrapper
// (MergeSemantics + Semantics(button:, selected:)) adds roles and state, no
// new words.
//
// HOW TO SEE IT FAIL: restore personal_info_screen.dart from
// cplus-run/mission19/before_copies/a11y/.

const _uid = '00000000-0000-4000-8000-0000000f4545';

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

  Future<void> open(
      WidgetTester t, Future<Map<String, dynamic>?> Function() profile) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(800, 3000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider.overrideWith((ref) => profile()),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      ],
      child: const MaterialApp(home: PersonalInfoScreen()),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  SemanticsData of(WidgetTester t, Finder f) =>
      t.getSemantics(f).getSemanticsData();

  testWidgets(
      'the Fitness Goal picker: options are buttons, the chosen one '
      'says so', (t) async {
    final h = t.ensureSemantics();
    await open(t, () async => _row);
    expect(of(t, find.text('Fitness Goal')).flagsCollection.isButton, isTrue,
        reason: 'THE defect: the row that opens the picker read as text');
    await t.tap(find.text('Fitness Goal'));
    await t.pumpAndSettle();
    final chosen = of(t, find.text('Build Muscle').last);
    expect(chosen.flagsCollection.isButton, isTrue,
        reason: 'THE defect: an option read as plain text');
    expect(chosen.flagsCollection.isSelected, Tristate.isTrue,
        reason: 'THE defect: the choice was shown by a check icon only');
    final other = of(t, find.text('Lose Fat'));
    expect(other.flagsCollection.isButton, isTrue);
    expect(other.flagsCollection.isSelected, Tristate.isFalse);
    await close(t);
    h.dispose();
  });

  testWidgets(
      'the Activity Level picker: options are buttons, the chosen one '
      'says so, with its description', (t) async {
    final h = t.ensureSemantics();
    await open(t, () async => _row);
    final row = of(t, find.text('Activity Level'));
    expect(row.flagsCollection.isButton, isTrue,
        reason: 'THE defect: the row that opens the picker read as text');
    await t.tap(find.text('Activity Level'));
    await t.pumpAndSettle();
    final chosen = of(t, find.text('Lightly Active').last);
    expect(chosen.flagsCollection.isButton, isTrue,
        reason: 'THE defect: an option read as plain text');
    expect(chosen.flagsCollection.isSelected, Tristate.isTrue,
        reason: 'THE defect: the choice was shown by a check icon only');
    expect(chosen.label, contains('1–3 days / week'),
        reason: 'one announcement: the option with its description');
    final other = of(t, find.text('Sedentary'));
    expect(other.flagsCollection.isSelected, Tristate.isFalse);
    await close(t);
    h.dispose();
  });

  testWidgets(
      'the Date of Birth row is a button, and still opens the date '
      'picker', (t) async {
    final h = t.ensureSemantics();
    await open(t, () async => _row);
    expect(of(t, find.text('Date of Birth')).flagsCollection.isButton, isTrue,
        reason: 'THE defect (found in passing, same class): the row that '
            'opens the date picker read as text');
    await t.tap(find.text('Date of Birth'));
    await t.pumpAndSettle();
    expect(find.byType(DatePickerDialog), findsOneWidget);
    await close(t);
    h.dispose();
  });

  testWidgets('control: picking an option still sets it', (t) async {
    await open(t, () async => _row);
    await t.tap(find.text('Fitness Goal'));
    await t.pumpAndSettle();
    await t.tap(find.text('Lose Fat'));
    await t.pumpAndSettle();
    expect(find.text('Lose Fat'), findsOneWidget,
        reason: 'the row shows the new choice');
    await close(t);
  });
}
