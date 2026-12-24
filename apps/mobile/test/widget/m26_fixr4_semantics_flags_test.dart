import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/qa/presentation/qa_center_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump_until.dart';
import '../support/two_coach_postgrest.dart';

// Mission 26 · FIXR4:
//  * R4X-1: Assign Habits › a preset cannot be tapped while the client's
//    current habits load, or after that read fails, and did not say it was
//    disabled.
//  * R4X-2: QA Center › the drawn progress bar merged into the category's
//    toggle, giving it a value ("0" for a group drawn as "—") and the
//    progress-bar role.
//
// MOCKED: support/two_coach_postgrest.dart (coach A's client page).
// HOW TO SEE IT FAIL: client_detail_screen.dart and qa_center_screen.dart from
// cplus-run/mission26/impl/FIXR4/before/ (logs/FF_all.log).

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
        {'client_id': _client, 'has_assessment': true, 'risk_level': 'high'}
      ])
      ..seed('subscriptions', memberA, [
        {'id': 's-1'}
      ])
      ..seed('client_habits', memberA, []);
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

  /// The client page, then the sheet; [before] arms the sheet's own read (the
  /// page reads `client_habits` too).
  Future<void> openHabits(WidgetTester t, void Function() before) async {
    await host(
        t,
        const ClientDetailScreen(
            clientId: _client, clientName: 'Alma Stone', owner: memberA));
    await pumpUntil(t, () => find.text('Assign Habits').evaluate().isNotEmpty,
        what: "A's client page");
    await frames(t);
    before();
    await t.tap(find.text('Assign Habits'));
    await frames(t);
  }

  SemanticsData preset(WidgetTester t) =>
      t.getSemantics(find.text('Water Intake')).getSemanticsData();

  void expectPreset(WidgetTester t, {required bool enabled}) {
    final data = preset(t);
    expect(data.flagsCollection.isButton, isTrue);
    expect(data.hasAction(SemanticsAction.tap), enabled, reason: 'premise');
    expect(data.flagsCollection.isEnabled,
        enabled ? Tristate.isTrue : Tristate.isFalse,
        reason: enabled
            ? 'a preset that can be tapped'
            : 'THE defect (R4X-1): not said to be disabled');
  }

  testWidgets(
      'THE defect: Assign Habits › while the habits load, a preset says it is '
      'disabled; once read, it does not', (t) async {
    final semantics = t.ensureSemantics();
    final hold = Completer<void>();
    addTearDown(() {
      if (!hold.isCompleted) hold.complete();
    });
    await openHabits(
        t, () => server.holds['GET client_habits:$memberA'] = hold);
    expectPreset(t, enabled: false);
    hold.complete();
    await frames(t);
    expectPreset(t, enabled: true);
    expect(reported, isEmpty);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: Assign Habits › after the read failed, a preset says it is '
      'disabled', (t) async {
    final semantics = t.ensureSemantics();
    await openHabits(t, () => server.fails.add('GET client_habits:$memberA'));
    expect(find.text("Couldn't load the current habits."), findsOneWidget,
        reason: 'premise');
    expectPreset(t, enabled: false);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: QA Center › a release category is a button with no value '
      'and no progress-bar role; its score text stays', (t) async {
    final semantics = t.ensureSemantics();
    // Recorded, not fixed (M24 · I4-X4): as
    // m26_w1_ea08_staff_tools_selected_test sets it aside.
    final forward = FlutterError.onError;
    FlutterError.onError = (d) {
      if (!d.toString().contains(
          'ListTile background color or ink splashes may be invisible')) {
        forward?.call(d);
      }
    };
    addTearDown(() => FlutterError.onError = forward);
    await host(t, const QaCenterScreen(debugTools: true));
    final row = find.descendant(
        of: find
            .ancestor(
                of: find.text('RELEASE CERTIFICATION'),
                matching: find.byType(Container))
            .first,
        matching: find.text('Feature'));
    final data = t.getSemantics(row).getSemanticsData();
    expect(data.flagsCollection.isButton, isTrue, reason: 'premise');
    expect(data.label, contains('—'), reason: 'premise: no score yet');
    expect(data.value, isEmpty,
        reason: 'THE defect (R4X-2): "—" was also said as 0');
    expect(data.role, isNot(SemanticsRole.progressBar),
        reason: 'THE defect (R4X-2): the toggle took the progress-bar role');
    expect(find.byType(LinearProgressIndicator), findsWidgets,
        reason: 'the bar is still drawn');
    semantics.dispose();
    await unmount(t);
  });
}
