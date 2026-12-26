import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsAction, SemanticsNode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

// Mission 27 · B6 · D-15 (M26 ledger §3): the intake's Consent step draws
// "I Agree — Start My Journey" dimmed (opacity 0.45) until all three items are
// checked, and a tap then does nothing (`onTap: () {}`). To a screen reader it
// was an enabled button with a tap action that did nothing: nothing said why.
//
// It is now said as not enabled, with no tap action, until all three are
// checked (the `enabled` flag the intake's other buttons already carry). What
// is drawn is unchanged: the same dimmed button, the same colours. A tap on
// it still does nothing. No new text: the button's name stays its label.
//
// Harness: the real flow, signed in (support/row_checking_postgrest.dart),
// opened on the Consent page, as m26_w4_ea08_intake_selected_test does.
// HOW TO SEE IT FAIL: intake_flow_screen.dart from
// cplus-run/mission27/implementations/B6_a11y_d10/before/
// (logs/FF_intake_before.log).

const _uid = '00000000-0000-4000-8000-0000000b6d15';
const _consentPage = 25;
const _label = 'I Agree — Start My Journey';
const _items = [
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

  Future<void> open(WidgetTester t) async {
    server.reads['user_profiles'] = {
      'id': _uid,
      'onboarding_step': _consentPage,
      'onboarding_complete': false,
    };
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1000, 4000);
    addTearDown(t.view.reset);
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: IntakeFlowScreen())));
    await settle(t);
    expect(page(t), _consentPage.toDouble(),
        reason: 'premise: the flow opened on Consent');
    expect(find.text(_label), findsOneWidget, reason: 'premise');
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  Future<void> check(WidgetTester t, String item) async {
    await t.ensureVisible(find.text(item));
    await t.pump();
    await t.tap(find.text(item));
    await settle(t, 2);
  }

  /// What is drawn for the button: its opacity, and the button itself.
  (double, Decoration?, Color?) drawn(WidgetTester t) {
    final label = find.text(_label);
    final opacity = t.widget<Opacity>(
        find.ancestor(of: label, matching: find.byType(Opacity)).first);
    final box = t.widget<AnimatedContainer>(find
        .ancestor(of: label, matching: find.byType(AnimatedContainer))
        .first);
    return (
      opacity.opacity,
      box.decoration,
      t.widget<Text>(label).style?.color
    );
  }

  /// What a screen reader is told: the label's node, and the node that says
  /// it is a button. Since M27 B6b (REVIEW_B6 F8) the button is one node of
  /// its own with its label merged in; the search upward below still accepts
  /// a node above, so these checks hold either way.
  void expectSaid(WidgetTester t, {required bool enabled}) {
    final text = t.getSemantics(find.text(_label));
    expect(text.label, _label, reason: 'its name stays its drawn label');
    SemanticsNode? button = text;
    while (button != null && !button.flagsCollection.isButton) {
      button = button.parent;
    }
    expect(button, isNotNull, reason: 'it says it is a button, as before');
    expect(button!.flagsCollection.isEnabled,
        enabled ? Tristate.isTrue : Tristate.isFalse,
        reason: enabled
            ? 'all three checked: it can be used'
            : 'THE defect (D-15): drawn dimmed, doing nothing, and said as '
                'an enabled button');
    for (final n in {text, button}) {
      expect(n.getSemanticsData().hasAction(SemanticsAction.tap), enabled,
          reason: enabled
              ? 'it can be activated'
              : 'THE defect (D-15): a tap action that does nothing');
    }
  }

  testWidgets(
      'THE defect: nothing checked, the dimmed button is said as not enabled, '
      'with no tap action', (t) async {
    final semantics = t.ensureSemantics();
    await open(t);
    expect(drawn(t).$1, 0.45, reason: 'premise: drawn dimmed');
    expectSaid(t, enabled: false);
    semantics.dispose();
    await close(t);
  });

  testWidgets(
      'THE defect: one and then two checked, still not enabled; all three, '
      'enabled, and it moves on', (t) async {
    final semantics = t.ensureSemantics();
    await open(t);
    await check(t, _items[0]);
    expectSaid(t, enabled: false);
    await check(t, _items[1]);
    expectSaid(t, enabled: false);
    expect(drawn(t).$1, 0.45, reason: 'premise: still drawn dimmed');
    await check(t, _items[2]);
    expect(drawn(t).$1, 1.0, reason: 'premise: drawn at full strength');
    expectSaid(t, enabled: true);
    await t.ensureVisible(find.text(_label));
    await t.pump();
    await t.tap(find.text(_label));
    await settle(t, 14);
    // M32 M27T · REVIEW_B6b F7: the exact next page, not "past Consent".
    expect(page(t), (_consentPage + 1).toDouble(),
        reason: 'all three checked, the button moves on one page, as before');
    semantics.dispose();
    await close(t);
  });

  testWidgets('THE defect: unchecking one makes it not enabled again',
      (t) async {
    final semantics = t.ensureSemantics();
    await open(t);
    for (final item in _items) {
      await check(t, item);
    }
    expectSaid(t, enabled: true);
    await check(t, _items[1]);
    expectSaid(t, enabled: false);
    semantics.dispose();
    await close(t);
  });

  testWidgets(
      'control (as before): what is drawn is the same, dimmed or not, apart '
      'from the opacity; a tap on the dimmed button does nothing', (t) async {
    await open(t);
    final before = drawn(t);
    await t.ensureVisible(find.text(_label));
    await t.pump();
    await t.tap(find.text(_label));
    await settle(t);
    expect(page(t), _consentPage.toDouble(),
        reason: 'the dimmed button does nothing');
    expect(drawn(t), before, reason: 'tapped: nothing drawn changes');
    for (final item in _items) {
      await check(t, item);
    }
    final after = drawn(t);
    expect(after.$1, 1.0);
    expect(after.$2, before.$2, reason: 'the button is drawn the same');
    expect(after.$3, before.$3, reason: 'and its label');
    await close(t);
  });
}
