import 'dart:ui' show Tristate;
import 'dart:async';
import 'dart:io';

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

// M18 · SA-4 and SA-6 (sweep SETTINGS_ACCOUNT_NOTIFICATIONS), and SA-8.
//
// SA-4: Personal Info's header "Save" was a bare GestureDetector around a
// Text: read as plain text, never "button", never dimmed while the form is
// locked — unlike the bottom Save on the same screen (`Semantics(button,
// enabled: canSave)`, P0-FL-48).
//
// SA-6: Settings printed a hard-coded "BUILD 001". The build number has one
// source, `kAppBuild` (lib/core/config/app_build.dart, the pubspec +N sent as
// x-app-build for the 236 build gate).
//
// SA-8: Settings' Sound Effects switch (`_PurpleToggle`) had no name and no
// on/off state for a screen reader; UX-54 fixed the same widget in
// notification_preferences_screen.dart. Source-checked here (Settings needs
// the whole signed-in shell to pump); the semantics pattern is UX-54's, whose
// own widget test pins it.
//
// HOW TO SEE IT FAIL: restore personal_info_screen.dart and
// settings_screen.dart from cplus-run/mission18/before_copies/sa4_sa6_sa8/.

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

  SemanticsData headerSave(WidgetTester t) =>
      t.getSemantics(find.text('Save').first).getSemanticsData();

  testWidgets('SA-4: the header Save is a button, enabled once loaded',
      (t) async {
    final h = t.ensureSemantics();
    await open(t, () async => _row);
    final d = headerSave(t);
    expect(d.flagsCollection.isButton, isTrue,
        reason: 'THE defect: read as plain text "Save"');
    expect(d.flagsCollection.isEnabled, isNot(Tristate.none));
    expect(d.flagsCollection.isEnabled, Tristate.isTrue);
    await close(t);
    h.dispose();
  });

  testWidgets('SA-4: while the form is locked the header Save says dimmed',
      (t) async {
    final h = t.ensureSemantics();
    await open(t, () async => throw StateError('profile read failed'));
    final d = headerSave(t);
    expect(d.flagsCollection.isButton, isTrue);
    expect(d.flagsCollection.isEnabled, isNot(Tristate.none),
        reason: 'THE defect: no enabled state');
    expect(d.flagsCollection.isEnabled, Tristate.isFalse,
        reason: 'THE defect: not said to be dimmed while locked');
    await close(t);
    h.dispose();
  });

  testWidgets('SA-3: the Gender chips are buttons and say which is chosen',
      (t) async {
    final h = t.ensureSemantics();
    await open(t, () async => _row); // Female
    SemanticsData chip(String g) =>
        t.getSemantics(find.text(g)).getSemanticsData();
    expect(chip('Female').flagsCollection.isButton, isTrue,
        reason: 'THE defect: read as plain text');
    expect(chip('Female').flagsCollection.isSelected, Tristate.isTrue,
        reason: 'THE defect: the choice was shown by colour only');
    expect(chip('Male').flagsCollection.isButton, isTrue);
    expect(chip('Male').flagsCollection.isSelected, isNot(Tristate.none));
    expect(chip('Male').flagsCollection.isSelected, Tristate.isFalse);
    await close(t);
    h.dispose();
  });

  testWidgets('review S12-10: while saving, the header Save says so',
      (t) async {
    final h = t.ensureSemantics();
    await open(t, () async => _row);
    final gate = server.gate = Completer<void>();
    await t.tap(find.text('Save').first);
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    expect(server.writes, isNotEmpty, reason: 'premise: the save is out');
    expect(find.bySemanticsLabel('Saving'), findsOneWidget,
        reason: 'S12-10: an unnamed "button, dimmed" while saving');
    await close(t);
    gate.complete();
    await t.pump();
    h.dispose();
  });

  final settings =
      File('lib/features/settings/presentation/settings_screen.dart');

  test('SA-6: Settings shows kAppBuild, not a hard-coded BUILD 001', () {
    final src = settings.readAsStringSync();
    expect(src.contains('(BUILD 001)'), isFalse,
        reason: 'THE defect: the build number was a literal');
    // Review S12-6: the import alone satisfied `contains('kAppBuild')`.
    expect(src, contains(r"(BUILD ${kAppBuild.toString().padLeft(3, '0')})"),
        reason: 'the footer prints kAppBuild');
  });

  test("SA-8: Settings' switch is named and says on/off (as UX-54)", () {
    final src = settings.readAsStringSync();
    final start = src.indexOf('class _PurpleToggle');
    expect(start, isNot(-1), reason: 'premise');
    final body = src.substring(start, src.indexOf('\n}\n', start));
    expect(body, contains('toggled: value'),
        reason: 'THE defect: no on/off state');
    expect(body, contains('label: label'), reason: 'THE defect: no name');
    // Review S12-6: excludeSemantics drops the GestureDetector's tap, so the
    // wrapper must carry its own.
    expect(body, contains('excludeSemantics: true'));
    expect(body, contains('onTap: () => onChanged(!value)'),
        reason: 'a screen reader could not switch it');
    expect(src, contains("label: 'Sound Effects'"),
        reason: "named by its row's visible title");
  });
}
