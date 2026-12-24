import 'dart:async';

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/compliance/presentation/compliance_dashboard_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show coachClientsProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump_until.dart';
import '../support/two_coach_postgrest.dart';

// Mission 16 · the Mission 15 review's minor-5 (roster reads).
//
// The real `tableTickerProvider` starts as loading and then emits 0 (its
// "initial tick", realtime.dart). A roster that watched it bare read itself
// on its first build and AGAIN on that 0, a microtask later: on a cold open
// the Compliance roster (seven queries) and the dashboard's client list were
// each read twice. The Mission 15 tests overrode the ticker with streams that
// never emit that 0, or cleared the calls after opening, so they missed it.
// `streakProvider` already reads past the initial 0 (dashboard_provider.dart);
// the two rosters now do the same.
//
// The second half of minor-5 — "keeps re-reading after the screen closes" —
// is pinned here as NOT happening: a roster nobody shows is not re-read on a
// tick (Riverpod flushes only listened providers); it is re-read once when
// shown again.
//
// HOW TO SEE IT FAIL: drop the `.select` from the two ticker watches.

void main() {
  late TwoCoachPostgrest server;
  late ProviderContainer c;
  late StreamController<int> rel;
  var relBuilds = 0;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = TwoCoachPostgrest();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    relBuilds = 0;
    server
      ..seed('coach_client_relationships', memberA, [
        {'client_id': 'cl-a', 'status': 'active', 'coach_id': memberA},
      ])
      ..seed('user_profiles', memberA, [
        {'id': 'cl-a', 'first_name': 'Alma', 'last_name': 'Stone'},
      ]);
    await signInAs(memberA);
    c = ProviderContainer(overrides: [
      // As the real ticker: loading, then its initial 0, then one per change.
      tableTickerProvider.overrideWith((ref, t) {
        if (t != 'coach_client_relationships') return Stream.value(0);
        relBuilds++;
        rel = StreamController<int>()..add(0);
        ref.onDispose(rel.close);
        return rel.stream;
      }),
    ]);
    c.listen(currentUserProvider, (_, __) {});
  });

  tearDown(() => c.dispose());

  int rels() => server.count('GET coach_client_relationships:$memberA');

  Future<void> frames(WidgetTester t, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> showCompliance(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 3000);
    addTearDown(t.view.reset);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: ComplianceDashboardScreen())));
    await pumpUntil(t, () => find.text('Alma Stone').evaluate().isNotEmpty,
        what: 'the roster');
    await frames(t);
  }

  group('Compliance roster', () {
    testWidgets('opening it reads the roster once', (t) async {
      await showCompliance(t);
      expect(relBuilds, 1, reason: 'premise: one ticker');
      expect(rels(), 1,
          reason: "THE defect: read again on the ticker's initial 0");
      expect(server.count('GET user_profiles:$memberA'), 1);
    });

    testWidgets('each relationship change reads it once more', (t) async {
      await showCompliance(t);
      final before = rels();
      rel.add(1);
      await frames(t);
      expect(rels(), before + 1);
      rel.add(2);
      await frames(t);
      expect(rels(), before + 2);
    });

    testWidgets('closed: a change reads nothing; shown again: read once',
        (t) async {
      await showCompliance(t);
      final before = rels();
      await t.pumpWidget(const SizedBox());
      await frames(t);
      rel.add(1);
      await frames(t);
      expect(rels(), before, reason: 'a roster nobody shows is not re-read');
      await t.pumpWidget(UncontrolledProviderScope(
          container: c,
          child: const MaterialApp(home: ComplianceDashboardScreen())));
      await frames(t);
      expect(rels(), before + 1,
          reason: 'the change while closed is read on return');
      expect(find.text('Alma Stone'), findsOneWidget);
    });
  });

  group("the dashboard's client list (coachClientsProvider)", () {
    testWidgets('read once when first watched', (t) async {
      final sub = c.listen(coachClientsProvider, (_, __) {});
      addTearDown(sub.close);
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await frames(t, 5);
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      expect(c.read(coachClientsProvider).hasValue, isTrue,
          reason: 'premise: read');
      expect(rels(), 1,
          reason: "THE defect: read again on the ticker's initial 0");
    });

    testWidgets('a relationship change reads it once more', (t) async {
      final sub = c.listen(coachClientsProvider, (_, __) {});
      addTearDown(sub.close);
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await frames(t, 5);
      final before = rels();
      rel.add(1);
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await frames(t, 5);
      expect(rels(), before + 1);
    });
  });
}
