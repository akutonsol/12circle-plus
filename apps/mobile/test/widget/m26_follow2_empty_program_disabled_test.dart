import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump_until.dart';
import '../support/two_coach_postgrest.dart';

// Mission 26 · FOLLOW2 · REVIEW_W1 F4: in Assign Workout Program, a program
// with no training days is dimmed and cannot be chosen, but a screen reader
// was told it was a button and not that it was disabled: a double-tap did
// nothing and nothing said why it would not. Its node now carries the
// disabled flag (`enabled: false`). Flag only: no word added, nothing drawn
// changes (its own line already says why).
//
// MOCKED: support/two_coach_postgrest.dart (coach A's client page, as
// m26_w1_ea08_coach_client_sheets_selected_test seeds it).
// HOW TO SEE IT FAIL: client_detail_screen.dart from
// cplus-run/mission26/impl/FOLLOW2/before/ (logs/F4_before.log).

const _client = 'cl-1';

void main() {
  late TwoCoachPostgrest server;
  late ProviderContainer c;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = TwoCoachPostgrest();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server
      ..seed('user_profiles', memberA, [
        {'id': _client, 'first_name': 'Alma', 'last_name': 'Stone'}
      ])
      ..seed('rpc/get_client_assessment', memberA, [
        {
          'client_id': _client,
          'has_assessment': true,
          'risk_level': 'high',
          'fitness_goal': 'lose_fat',
        }
      ])
      ..seed('subscriptions', memberA, [
        {'id': 's-1'}
      ])
      ..seed('workout_programs', memberA, [
        {'id': 'prog-a', 'name': 'Plan of A', 'duration_weeks': 8, 'goal': ''},
        {
          'id': 'prog-empty',
          'name': 'Plan with no days',
          'duration_weeks': 4,
          'goal': '',
          'program_workouts': [
            {'count': 0}
          ],
        },
      ]);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  Future<void> frames(WidgetTester t, [int n = 6]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> host(WidgetTester t, Widget home) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 4600);
    addTearDown(t.view.reset);
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    ]);
    c.listen(currentUserProvider, (_, __) {});
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: MaterialApp(home: home)));
    await frames(t);
  }

  Future<void> unmount(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    c.dispose();
    await t.pump(const Duration(seconds: 5));
  }

  testWidgets('THE defect: a program that cannot be chosen says it is disabled',
      (t) async {
    final semantics = t.ensureSemantics();
    await host(
        t,
        const ClientDetailScreen(
            clientId: _client, clientName: 'Alma Stone', owner: memberA));
    await pumpUntil(
        t, () => find.text('Assign / Change Program').evaluate().isNotEmpty,
        what: "A's client page");
    await frames(t);
    await t.tap(find.text('Assign / Change Program'));
    await pumpUntil(
        t, () => find.text('Plan with no days').evaluate().isNotEmpty,
        what: 'the programs');
    await frames(t);

    final empty = t.getSemantics(find.text('Plan with no days'));
    expect(empty.label, contains('No training days yet'),
        reason: 'premise: the dimmed card, with its drawn reason');
    expect(empty.flagsCollection.isButton, isTrue);
    expect(empty.getSemanticsData().hasAction(SemanticsAction.tap), isFalse,
        reason: 'premise: it cannot be chosen');
    expect(empty.flagsCollection.isEnabled, Tristate.isFalse,
        reason: 'THE defect (REVIEW_W1 F4): not said to be disabled');

    final ready = t.getSemantics(find.text('Plan of A'));
    expect(ready.flagsCollection.isButton, isTrue);
    expect(ready.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    expect(ready.flagsCollection.isEnabled, Tristate.isTrue,
        reason: 'control: a program that can be chosen is not disabled');
    expect(reported, isEmpty);
    semantics.dispose();
    await unmount(t);
  });
}
