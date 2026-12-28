import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

// Mission 33 · PK-7 (survey D16; team/m27t_ux_r1.out finding 2): the
// M32 M27T test of `_GradientButton`'s Semantics tap
// (m27_b6b_f8_gradient_button_one_node_test.dart) proved "not twice" only
// through the Final page's label. A second synchronous onTap reaches `_next`'s
// else branch (step 26 is the last) and runs `_finish`; if that save failed,
// `_saving` would be false again and "Enter 12 Circle" back by the time the
// test looked, so the label check could pass falsely.
//
// This test asserts on what `_finish` SENDS, recorded when it is sent: after
// one SemanticsAction.tap on Consent's node, no finish write went out — no
// upsert of the answers (`POST /rest/v1/user_profiles`), no
// `onboarding_complete: true`, no `generate_client_plan`. The lead's mutant
// (Semantics `onTap` calling the callback twice) must fail here whatever the
// finish save answers; the second case makes that save fail on purpose to
// show the label check alone would not have caught it.
//
// Harness: the real flow, signed in (support/row_checking_postgrest.dart),
// opened on Consent, as the m27_b6b_f8 test does.
// HOW TO SEE IT FAIL: the PK-7 mutant on intake_flow_screen.dart's
// `_GradientButton` Semantics (cplus-run/autonomous-48h/mission33; the lead
// runs it).

const _uid = '00000000-0000-4000-8000-0000033a7d16';
const _consentPage = 25;
const _consentItems = [
  'I confirm that the information I have provided is accurate to the best '
      'of my knowledge.',
  'I understand that participation in exercise carries inherent risks and I '
      'take responsibility for my own safety.',
  'I agree to consult a physician if recommended based on my health '
      'screening responses.',
];

/// A write `_finish` makes (and no step save does).
bool _finishWrite(String w) =>
    w.startsWith('POST /rest/v1/user_profiles') ||
    w.contains('"onboarding_complete":true') ||
    w.contains('/rpc/generate_client_plan');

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

  Future<void> openConsentChecked(WidgetTester t) async {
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
    expect(page(t), _consentPage.toDouble(), reason: 'premise: on Consent');
    for (final item in _consentItems) {
      await t.ensureVisible(find.text(item));
      await t.pump();
      await t.tap(find.text(item));
      await settle(t, 2);
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  /// Performs the tap action on Consent's button node, as a screen reader.
  Future<void> screenReaderTap(WidgetTester t) async {
    final node = t.getSemantics(find.text('I Agree — Start My Journey'));
    expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue,
        reason: 'premise: enabled, with a tap action');
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await settle(t, 14);
  }

  testWidgets(
      'SemanticsAction.tap on Consent runs onTap once: it moves to the Final '
      'page and no finish write is sent', (t) async {
    final semantics = t.ensureSemantics();
    await openConsentChecked(t);
    expect(server.writes.where(_finishWrite), isEmpty, reason: 'premise');
    await screenReaderTap(t);
    expect(page(t), (_consentPage + 1).toDouble(),
        reason: 'premise: one page on');
    expect(server.writes.where(_finishWrite), isEmpty,
        reason: 'THE gap (M27T UX 2): onTap ran a second time and `_next` '
            'ran `_finish` (it saved and completed the intake unasked)');
    expect(reported.where((f) => f.origin.startsWith('intake.finish')),
        isEmpty);
    expect(find.text('Enter 12 Circle'), findsOneWidget);
    semantics.dispose();
    await close(t);
  });

  testWidgets(
      'the same, with any finish save refused: still no finish write sent '
      '(a refused finish can leave "Enter 12 Circle" on screen, so the label '
      'is not relied on)', (t) async {
    final semantics = t.ensureSemantics();
    await openConsentChecked(t);
    server
      ..mode = WriteMode.serverError
      ..modeAppliesTo = _finishWrite;
    await screenReaderTap(t);
    expect(page(t), (_consentPage + 1).toDouble(),
        reason: 'premise: one page on');
    expect(server.writes.where(_finishWrite), isEmpty,
        reason: 'THE gap (M27T UX 2): onTap ran a second time and `_finish` '
            'sent the answers');
    expect(reported.where((f) => f.origin.startsWith('intake.finish')),
        isEmpty, reason: 'no refused finish was recorded either');
    semantics.dispose();
    await close(t);
  });
}
