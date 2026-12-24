import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/settings/presentation/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/profile_read_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// Mission 23 · P3 · G-09 (category-1 part): the Settings rows that act on a
// tap were bare GestureDetectors, read by a screen reader as plain text,
// never as "button". Fixed as profile_screen.dart's "M18 · 5.2" is (one
// button node, its texts read together), but with Semantics(container: true)
// rather than MergeSemantics: MergeSemantics swallowed Subscription's own
// "Try again" plan chip (UX-N1) into the row — the control test below, and
// logs/G-09_probe_wholerow_merge.wt.log.
//
// NOT IN SCOPE, AND PINNED AS UNCHANGED: the inert rows (Language, Sound
// Effects: OD-M17-08) and the Help centre `open_in_new` icon (OD-M18-127).
// A row with no tap is not given a role it does not have.
//
// Harness: profile_read_failure_not_member_defaults_test's — the real
// SettingsScreen over the fake PostgREST, signed in. MOCKED.
// HOW TO SEE IT FAIL: settings_screen.dart from the worktree before M23 AD
// (failfirst: cplus-run/mission23/p3_impl/AD/logs/G-09_before.wt.log).

const _uid = '00000000-0000-4000-8000-0000000f2309';

final _stored = <String, Object?>{
  'id': _uid,
  'first_name': 'Ana',
  'last_name': 'Lee',
  'email': 'ana@example.com',
  'role': 'client',
  'unit_preference': 'metric',
};

void main() {
  late ProfileReadPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = ProfileReadPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.profile = Map.of(_stored);
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  Future<void> open(WidgetTester tester, {bool planFails = false}) async {
    await tester.binding.setSurfaceSize(const Size(600, 3200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        clientPlanProvider.overrideWith((ref) async => planFails
            ? throw StateError('client_plan failed')
            : ClientPlan.selfGuided),
      ],
      child: const MaterialApp(home: SettingsScreen()),
    ));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 30));
    await tester.pumpAndSettle();
  }

  SemanticsNode nodeOf(WidgetTester tester, String text) {
    final f = find.text(text);
    expect(f, findsOneWidget, reason: 'premise: one "$text" on Settings');
    return tester.getSemantics(f);
  }

  testWidgets('the rows that act on a tap are announced as buttons',
      (tester) async {
    final h = tester.ensureSemantics();
    await open(tester);
    expect(nodeOf(tester, 'Sign out'),
        isSemantics(label: 'Sign out', isButton: true, hasTapAction: true),
        reason: 'THE defect: "Sign out" was read as plain text');
    for (final row in [
      'Connected Apps',
      'Heart Rate Zones',
      'Notification Preferences',
      'Change password',
      'Help centre',
      'Privacy policy',
      'Subscription',
    ]) {
      expect(
          nodeOf(tester, row), isSemantics(isButton: true, hasTapAction: true),
          reason: 'THE defect: "$row" was not a button');
    }
    // The profile row (name + email) is one button, as it is one tap.
    final profile = nodeOf(tester, 'Ana Lee');
    expect(profile, isSemantics(isButton: true, hasTapAction: true),
        reason: 'THE defect: the profile row was not a button');
    expect(profile.getSemanticsData().label, contains('ana@example.com'),
        reason: 'merged: the row is read as one control');
    h.dispose();
  });

  testWidgets(
      'control: rows with no tap get no button role (OD-M17-08 rows '
      'unchanged)', (tester) async {
    final h = tester.ensureSemantics();
    await open(tester);
    for (final row in ['Language', 'Dark Mode']) {
      final d = nodeOf(tester, row).getSemanticsData();
      expect(d.flagsCollection.isButton, isFalse,
          reason: '"$row" has no tap and must not be called a button');
    }
    // Language's "English (US)" is still its own text, not merged in.
    expect(nodeOf(tester, 'English (US)').getSemanticsData().label,
        'English (US)');
    // Sound Effects keeps its own switch (M18 · SA-8): not merged away.
    expect(find.bySemanticsLabel('Sound Effects'), findsWidgets);
    h.dispose();
  });

  testWidgets(
      'control: a failed plan read keeps its own "Try again" button inside the '
      'Subscription row (UX-N1), not merged into the row', (tester) async {
    final h = tester.ensureSemantics();
    await open(tester, planFails: true);
    final retry = find.bySemanticsLabel(RegExp(r'Try again$'));
    expect(retry, findsOneWidget,
        reason: 'the chip retry is still its own node');
    final d = tester.getSemantics(retry).getSemanticsData();
    expect(d.flagsCollection.isButton, isTrue);
    expect(d.label, isNot(contains('Subscription')),
        reason: 'not merged into the row');
    h.dispose();
  });

  testWidgets('a tap still does what it did (Sign out opens its confirm)',
      (tester) async {
    await open(tester);
    await tester.tap(find.text('Sign out'));
    await tester.pumpAndSettle();
    expect(find.text('Sign out'), findsNWidgets(3),
        reason: 'the row, the dialog title and the dialog action');
  });
}
