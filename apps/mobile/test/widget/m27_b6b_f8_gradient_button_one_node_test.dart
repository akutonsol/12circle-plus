import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

// Mission 27 · B6b · B6-F8 (REVIEW_B6), the intake's `_GradientButton`: its
// Semantics was not a container. Its button and enabled flags joined a node
// the size of the whole page, and when it could be used its label sat in a
// separate node with a tap action but no button role. A screen reader heard
// the label, not "button", or a page-sized "button".
//
// Each intake button is now one node of its own: its label, the button role,
// its enabled state, and a tap action only when a tap does something. No new
// text, and nothing drawn changes: the name is still the drawn label.
//
// Harness: the real flow, signed in (support/row_checking_postgrest.dart),
// opened on each page that has one, as m27_b6_d15_consent_button_disabled_test
// does. HOW TO SEE IT FAIL: intake_flow_screen.dart from
// cplus-run/mission27/implementations/B6b_review_fixes/before/
// (logs/FF_f8_intake_before.log).

const _uid = '00000000-0000-4000-8000-0000000b6bf8';
const _source = 'lib/features/onboarding/presentation/intake_flow_screen.dart';

/// The pages with a `_GradientButton`, by page index.
const _pages = <int, String>{
  2: 'PAR-Q',
  3: 'Medical History',
  4: 'Injuries',
  5: 'Primary Goal',
  6: 'Activities',
  7: 'Target Timeline',
  8: 'Experience',
  9: 'Height',
  10: 'Weight',
  11: 'Target Weight',
  12: 'Weight Goal Summary',
  13: 'Activity Level',
  14: 'Training Frequency',
  15: 'Training Location',
  16: 'Lifestyle',
  17: 'Nutrition Goal',
  18: 'Dietary Restrictions',
  19: 'Protein Confidence',
  20: 'Biggest Challenges',
  21: 'Progress Photos',
  23: 'Choose Coach',
  25: 'Consent',
  26: 'Final',
};

const _consentPage = 25;
const _consentItems = [
  'I confirm that the information I have provided is accurate to the best '
      'of my knowledge.',
  'I understand that participation in exercise carries inherent risks and I '
      'take responsibility for my own safety.',
  'I agree to consult a physician if recommended based on my health '
      'screening responses.',
];

void main() {
  final server = RowCheckingPostgrest(_uid);
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  double page(WidgetTester t) =>
      t.widget<PageView>(find.byType(PageView)).controller!.page!;

  Future<void> open(WidgetTester t, int at) async {
    server.reads['user_profiles'] = {
      'id': _uid,
      'onboarding_step': at,
      'onboarding_complete': false,
    };
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1000, 4000);
    addTearDown(t.view.reset);
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: IntakeFlowScreen())));
    await settle(t);
    expect(page(t), at.toDouble(), reason: 'premise: the flow opened there');
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  final button = find
      .byWidgetPredicate((w) => w.runtimeType.toString() == '_GradientButton');

  /// What a screen reader is told for [at]: one node, the button's own (its
  /// size), with its drawn label, the button role, its enabled state, and a
  /// tap action only when a tap does something.
  void expectOneNode(WidgetTester t, Finder at) {
    final w = t.widget(at) as dynamic;
    final on = (w.active as bool?) ?? (w.enabled as bool);
    final tap = on && w.onTap != null;
    final text = t.widget<Text>(
        find.descendant(of: at, matching: find.byType(Text)).first);
    final node = t.getSemantics(
        find.descendant(of: at, matching: find.byType(Text)).first);
    final data = node.getSemanticsData();
    final what = '"${text.data}" (${on ? 'enabled' : 'not enabled'})';
    expect(node.label, text.data,
        reason: '$what: its name stays its drawn label');
    expect(node.flagsCollection.isButton, isTrue,
        reason: 'THE defect (B6-F8): $what: its label\'s node is not a '
            'button');
    expect(node.rect.size, t.getSize(at),
        reason: 'THE defect (B6-F8): $what: the button\'s node is not its '
            'own (a page-sized node)');
    expect(
        node.flagsCollection.isEnabled, on ? Tristate.isTrue : Tristate.isFalse,
        reason: '$what: its enabled state, on the same node');
    expect(data.hasAction(SemanticsAction.tap), tap,
        reason: '$what: a tap action only when a tap does something');
    expect(node.childrenCount, 0,
        reason: '$what: one node, its label merged into it');
  }

  test('every _GradientButton use is on a page this test opens', () {
    final uses = RegExp(r'\b_GradientButton\(')
        .allMatches(File(_source).readAsStringSync())
        .length;
    // The constructor (`const _GradientButton({`) is one match.
    expect(uses - 1, _pages.length,
        reason: 'a new intake button needs its page added here');
  });

  for (final entry in _pages.entries) {
    testWidgets(
        'THE defect: ${entry.value} (page ${entry.key}): its button is one '
        'node, with its label and the button role', (t) async {
      final semantics = t.ensureSemantics();
      await open(t, entry.key);
      expect(button, findsOneWidget, reason: 'premise: the page\'s button');
      expectOneNode(t, button);
      semantics.dispose();
      await close(t);
    });
  }

  testWidgets(
      'THE defect: Consent, all three checked (enabled, with a tap): one node; '
      'and it still moves on', (t) async {
    final semantics = t.ensureSemantics();
    await open(t, _consentPage);
    for (final item in _consentItems) {
      await t.ensureVisible(find.text(item));
      await t.pump();
      await t.tap(find.text(item));
      await settle(t, 2);
    }
    expect((t.widget(button) as dynamic).enabled as bool, isTrue,
        reason: 'premise: enabled');
    expectOneNode(t, button);
    final label = find.text('I Agree — Start My Journey');
    await t.ensureVisible(label);
    await t.pump();
    await t.tap(label);
    await settle(t, 14);
    // M32 M27T · REVIEW_B6b F7: the exact next page, not "past Consent".
    expect(page(t), (_consentPage + 1).toDouble(),
        reason: 'a tap moves on one page, as before');
    semantics.dispose();
    await close(t);
  });

  // M32 M27T · REVIEW_B6b F7: the node's tap action, performed as a screen
  // reader does, calls the button's onTap exactly once. Consent's onTap is
  // the flow's `_next`: one call moves to the Final page (26) and saves step
  // 26 once; a second call would run `_finish` (26 is the last step), which
  // turns the Final page's "Enter 12 Circle" into "Loading..." or leaves it.
  testWidgets(
      'Consent, all three checked: SemanticsAction.tap on its node moves on '
      'exactly once', (t) async {
    final semantics = t.ensureSemantics();
    await open(t, _consentPage);
    for (final item in _consentItems) {
      await t.ensureVisible(find.text(item));
      await t.pump();
      await t.tap(find.text(item));
      await settle(t, 2);
    }
    final label = find.text('I Agree — Start My Journey');
    final node = t.getSemantics(label);
    expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue,
        reason: 'premise: enabled, with a tap action');
    // `_writeProgress`'s phase 1 (step and flag on their own); phase 2's data
    // update also carries the step, so it is not matched.
    bool stepWrite(String w) =>
        w.endsWith('{"onboarding_step":26,"onboarding_complete":false}');
    final before = server.writes.where(stepWrite).length;
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await settle(t, 14);
    expect(page(t), (_consentPage + 1).toDouble(),
        reason: 'the tap action moves on one page');
    expect(server.writes.where(stepWrite).length, before + 1,
        reason: 'onTap called once: one phase-1 save of step 26');
    expect(find.text('Enter 12 Circle'), findsOneWidget,
        reason: 'onTap not called a second time (that would run _finish)');
    expect(find.text('Loading...'), findsNothing);
    semantics.dispose();
    await close(t);
  });
}
