import 'dart:async';

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/compliance/presentation/compliance_dashboard_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump_until.dart';
import '../support/two_coach_postgrest.dart';

// Mission 15 · coach–client D6: a FORMER client.
//
//   * the Compliance roster was read once per session and never followed the
//     relationship table: a client who ended the coaching stayed on it;
//   * their card then opened a client page that the profile read no longer
//     admits (RLS: an ended coach sees no profile), and `clientDetailProvider`
//     answered that with an empty map — the four tabs drawn over nothing, as
//     if it were the client's real (empty) record.
//
// HOW TO SEE IT FAIL: swap in the r3 compliance_provider.dart and
// coach_ecosystem_provider.dart.

void main() {
  late TwoCoachPostgrest server;
  late ProviderContainer c;
  late StreamController<int> relTicks;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = TwoCoachPostgrest();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    server
      ..seed('coach_client_relationships', memberA, [
        {'client_id': 'cl-a', 'status': 'active', 'coach_id': memberA},
        {'client_id': 'cl-c', 'status': 'active', 'coach_id': memberA},
      ])
      ..seed('user_profiles', memberA, [
        {'id': 'cl-a', 'first_name': 'Alma', 'last_name': 'Stone'},
        {'id': 'cl-c', 'first_name': 'Cleo', 'last_name': 'Marsh'},
      ]);
    await signInAs(memberA);
  });

  Finder alma() => find.text('Alma Stone');
  Finder cleo() => find.text('Cleo Marsh');
  bool seen(Finder f) => f.evaluate().isNotEmpty;

  Future<void> frames(WidgetTester tester, [int n = 6]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> show(WidgetTester tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 3000);
    addTearDown(tester.view.reset);
    relTicks = StreamController<int>.broadcast();
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) =>
          t == 'coach_client_relationships' ? relTicks.stream : Stream.value(0)),
    ]);
    c.listen(currentUserProvider, (_, __) {});
    await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: ComplianceDashboardScreen())));
    await pumpUntil(tester, () => seen(alma()) && seen(cleo()),
        what: "A's roster");
    await frames(tester);
  }

  Future<void> unmount(WidgetTester tester) async {
    for (final h in server.holds.values) {
      if (!h.isCompleted) h.complete();
    }
    await tester.pumpWidget(const SizedBox());
    c.dispose();
    await relTicks.close();
    await tester.pump(const Duration(seconds: 5));
  }

  /// Cleo ends the coaching: her row is no longer active, and RLS no longer
  /// shows her profile to A.
  void cleoLeaves() {
    server.data['coach_client_relationships']![memberA]!
        .removeWhere((r) => r['client_id'] == 'cl-c');
    server.data['user_profiles']![memberA]!
        .removeWhere((r) => r['id'] == 'cl-c');
  }

  testWidgets('a client who ended the coaching leaves the open roster',
      (tester) async {
    await show(tester);
    final reads = server.count('GET coach_client_relationships:$memberA');
    cleoLeaves();
    relTicks.add(1);
    await pumpUntil(
        tester,
        () =>
            server.count('GET coach_client_relationships:$memberA') > reads &&
            seen(alma()),
        what: 'the roster re-read after the relationship change',
        timeout: const Duration(seconds: 5));
    await frames(tester);
    expect(cleo(), findsNothing,
        reason: 'THE defect: the roster was read once and kept her');
    expect(alma(), findsOneWidget, reason: 'the active client stays');
    await unmount(tester);
  });

  testWidgets('control: no relationship change, no second roster read',
      (tester) async {
    await show(tester);
    final reads = server.count('GET coach_client_relationships:$memberA');
    await frames(tester, 10);
    expect(server.count('GET coach_client_relationships:$memberA'), reads);
    expect(cleo(), findsOneWidget);
    await unmount(tester);
  });

  testWidgets("a former client's card does not open a blank client record",
      (tester) async {
    await show(tester);
    // The card is still on screen (it was tapped before any tick arrived).
    cleoLeaves();
    await tester.tap(cleo());
    await pumpUntil(tester, () => seen(find.byType(ClientDetailScreen)),
        what: 'the client page');
    await frames(tester, 10);
    final page = find.byType(ClientDetailScreen);
    expect(
        find.descendant(
            of: page, matching: find.text('Could not load this client')),
        findsOneWidget,
        reason: 'THE defect: an unreadable profile was drawn as an empty '
            'client record');
    expect(find.descendant(of: page, matching: find.byType(TabBarView)),
        findsNothing);
    await unmount(tester);
  });

  testWidgets("control: an active client's card opens their record",
      (tester) async {
    await show(tester);
    await tester.tap(alma());
    await pumpUntil(tester, () => seen(find.byType(ClientDetailScreen)),
        what: 'the client page');
    await frames(tester, 10);
    final page = find.byType(ClientDetailScreen);
    expect(find.descendant(of: page, matching: find.byType(TabBarView)),
        findsOneWidget);
    expect(
        find.descendant(
            of: page, matching: find.text('Could not load this client')),
        findsNothing);
    await unmount(tester);
  });
}
