import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/action_items/presentation/assign_action_item_sheet.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach_notes/presentation/coach_notes_sheet.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsNode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump_until.dart';
import '../support/two_coach_postgrest.dart';

// Mission 26 · W1 · EA-I4-08 (TRIAGE_M26 §2, B6 sites), the client page and
// the sheets a coach opens from it:
//  * Assign Action Item › Category (assign_action_item_sheet.dart:163),
//  * Private Notes › tag chips (coach_notes_sheet.dart:178),
//  * Assign Workout Program › the program list (client_detail_screen.dart
//    :2453),
//  * Assign Habits › the presets (client_detail_screen.dart:2902, several at
//    once; a chosen preset with a target holds its own text field).
// Each choice was drawn (a filled chip, a check icon) and not said: a screen
// reader read the drawn text with no role and nothing saying which was
// chosen. Each now carries its flags only (button, selected, and for a
// one-of choice inMutuallyExclusiveGroup), as M18 · NP-11 / M25 W1-W2 do; its
// name stays its drawn text, and nothing drawn changes. A preset's target
// field stays a field of its own, not merged into the preset's button.
//
// MOCKED: support/two_coach_postgrest.dart (coach A's client page, as
// coach_client_sheets_follow_signin_test seeds it).
// HOW TO SEE IT FAIL: the three lib files from
// cplus-run/mission26/impl/W1/before/ (logs/EA08_before.log).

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
        {'id': 'prog-b', 'name': 'Plan of B', 'duration_weeks': 4, 'goal': ''},
      ])
      ..seed('client_habits', memberA, [
        {
          'name': 'Steps',
          'emoji': 'x',
          'unit': 'steps',
          'target_value': 7654,
        }
      ])
      ..seed('coach_notes', memberA, []);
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

  Widget launcher() => Scaffold(
        body: Consumer(
          builder: (context, ref, _) => Column(children: [
            TextButton(
                onPressed: () =>
                    showCoachNotesSheet(context, ref, _client, 'Alma Stone'),
                child: const Text('notes')),
            TextButton(
                onPressed: () =>
                    showAssignActionItemSheet(context, ref, _client),
                child: const Text('action')),
          ]),
        ),
      );

  Future<void> page(WidgetTester t) async {
    await host(
        t,
        const ClientDetailScreen(
            clientId: _client, clientName: 'Alma Stone', owner: memberA));
    await pumpUntil(t, () => find.text('Assign Habits').evaluate().isNotEmpty,
        what: "A's client page");
    await frames(t);
  }

  /// The node [label]'s drawn text belongs to: a button whose selected state
  /// is [selected]; [oneOf] when it is one choice of several.
  SemanticsNode expectChoice(WidgetTester t, Finder text,
      {required bool selected, bool oneOf = true}) {
    final node = t.getSemantics(text);
    final drawn = t.widget<Text>(text).data!;
    expect(node.label, contains(drawn), reason: 'its name is its drawn text');
    final flags = node.flagsCollection;
    expect(flags.isButton, isTrue,
        reason: 'THE defect: "$drawn" had no role (EA-I4-08)');
    expect(flags.isSelected, selected ? Tristate.isTrue : Tristate.isFalse,
        reason: selected
            ? 'THE defect: "$drawn" is chosen and did not say so'
            : 'THE defect: "$drawn" had no selected state at all');
    expect(flags.isInMutuallyExclusiveGroup, oneOf,
        reason: oneOf ? 'one choice of several' : 'several may be chosen');
    return node;
  }

  testWidgets(
      'THE defect: Assign Action Item › Category says which is chosen, and '
      'it moves', (t) async {
    final semantics = t.ensureSemantics();
    await host(t, launcher());
    await t.tap(find.text('action'));
    await frames(t);
    expectChoice(t, find.text('📋 Daily'), selected: true);
    expectChoice(t, find.text('🥗 Nutrition'), selected: false);
    await t.tap(find.text('🥗 Nutrition'));
    await t.pump();
    expectChoice(t, find.text('🥗 Nutrition'), selected: true);
    expectChoice(t, find.text('📋 Daily'), selected: false);
    expect(reported, isEmpty);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: Private Notes › the tag chips say which is chosen, and it '
      'moves', (t) async {
    final semantics = t.ensureSemantics();
    await host(t, launcher());
    await t.tap(find.text('notes'));
    await frames(t);
    expectChoice(t, find.text('📝 general'), selected: true);
    expectChoice(t, find.text('🩹 injury'), selected: false);
    await t.tap(find.text('🩹 injury'));
    await t.pump();
    expectChoice(t, find.text('🩹 injury'), selected: true);
    expectChoice(t, find.text('📝 general'), selected: false);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: Assign Workout Program › each program says whether it is '
      'the one chosen', (t) async {
    final semantics = t.ensureSemantics();
    await page(t);
    await t.tap(find.text('Assign / Change Program'));
    await pumpUntil(t, () => find.text('Plan of B').evaluate().isNotEmpty,
        what: 'the programs');
    await frames(t);
    expectChoice(t, find.text('Plan of A'), selected: false);
    expectChoice(t, find.text('Plan of B'), selected: false);
    await t.tap(find.text('Plan of B'));
    await t.pump();
    expect(find.byIcon(Icons.check_circle), findsOneWidget,
        reason: 'premise: drawn as chosen');
    expectChoice(t, find.text('Plan of B'), selected: true);
    expectChoice(t, find.text('Plan of A'), selected: false);
    semantics.dispose();
    await unmount(t);
  });

  /// [name] in the open Assign Habits sheet (the page lists habits too).
  Finder preset(String name) =>
      find.descendant(of: find.byType(BottomSheet), matching: find.text(name));

  testWidgets(
      'THE defect: Assign Habits › each preset says whether it is chosen; a '
      "chosen preset's target stays a field of its own", (t) async {
    final semantics = t.ensureSemantics();
    await page(t);
    await t.tap(find.text('Assign Habits').last);
    await pumpUntil(t, () => find.text('Assign 1 Habit').evaluate().isNotEmpty,
        what: 'the current habits, prefilled');
    await frames(t);
    final steps =
        expectChoice(t, preset('Steps'), selected: true, oneOf: false);
    expectChoice(t, preset('Sleep'), selected: false, oneOf: false);
    // The target field (7654) is its own node, a text field, under the
    // preset's button: not merged into it.
    final fields = <SemanticsNode>[];
    void collect(SemanticsNode n) => n.visitChildren((c) {
          if (c.flagsCollection.isTextField) fields.add(c);
          collect(c);
          return true;
        });
    collect(steps);
    expect(fields.map((f) => f.value), ['7654'],
        reason: "the target field is a node of its own under the preset's "
            'button');
    expect(steps.flagsCollection.isTextField, isFalse,
        reason: "the field is not merged into the preset's button");
    expect(steps.label, isNot(contains('7654')));
    // Choosing another moves it, and keeps the first.
    await t.tap(preset('Sleep'));
    await t.pump();
    expectChoice(t, preset('Sleep'), selected: true, oneOf: false);
    expectChoice(t, preset('Steps'), selected: true, oneOf: false);
    expect(find.text('Assign 2 Habits'), findsOneWidget);
    semantics.dispose();
    await unmount(t);
  });
}
