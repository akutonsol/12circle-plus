import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:circle_fitness/features/profile/presentation/profile_screen.dart';

import '../support/account_app.dart';

// Mission 18 · 5.2 accessibility · what a screen reader is told.
//
// Found by running Flutter's accessibility guidelines over the real app
// (cplus-run/mission18/a11y/probe.log):
//  * the coach bar's centre button (an animated logo, to the Coach Directory)
//    had no name: a screen reader found a tappable image and said nothing;
//  * the Weight tab's "+" (it opens Log Weight) had no name and no node of
//    its own: its tap was merged into the whole tab panel, so a screen
//    reader found an unnamed tappable panel the size of the screen;
//  * the five bottom-bar destinations (and the coach's four), Train's
//    History / Exercise Library and Profile's Edit Profile were tappable but
//    not buttons: a screen reader did not say "button", nor which tab is on.
// Each now says what it is. The names are words the app already draws: the
// bar's labels, the Train tooltips, "Edit Profile", and the titles of the
// screen or sheet each opens ("Coach Directory", "Log Weight"). Nothing
// drawn changes. (The new names are listed for the owner as M17 listed its
// screen-reader words: OWNER_DECISIONS_M18, OD-M18-03.)
//
// The sizes, the contrast and Android's 48 dp the same probe found are
// visible changes, for the owner (OD-M18-03, OD-M18-04); this file does not
// touch them.
//
// Harness: the real app root, router and screens on the fake server
// (support/account_app.dart). MOCKED.
// HOW TO SEE IT FAIL: app_shell.dart, progress_screen.dart,
// train_hub_screen.dart and profile_screen.dart from
// cplus-run/mission18/before_copies/a11y/ (failfirst/m18_a11y_prefix.log).

final _server = AccountServer();
final _realtime = FakeRealtime();

/// The shell's bottom bar (a private widget: found by its type's name).
final _bar = find.byWidgetPredicate(
    (w) => w.runtimeType.toString() == '_PersistentNav',
    description: 'the bottom bar');

/// Progress's "+" (private too).
final _progressFab = find.byWidgetPredicate(
    (w) => w.runtimeType.toString() == '_ProgressFab',
    description: 'the Progress +');

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    // The image cache asks for a directory; never answering keeps it idle.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) => Completer<Object?>().future);
    await initAccountSupabase(_server, _realtime, MemoryStore());
  });

  setUp(() {
    _server.reset();
    setFailureSink((_) {});
    addTearDown(resetFailureSink);
    Map<String, Object?> profile(String id, String first, String role) => {
          'id': id,
          'role': role,
          'onboarding_complete': true,
          'first_name': first,
          'last_name': 'L',
          'coaching_mode': 'coach_guided',
          'created_at': '2026-01-02T10:00:00Z',
        };
    _server.rows['user_profiles:$acctA'] = [profile(acctA, 'Alba', 'client')];
    _server.rows['user_profiles:$acctB'] = [profile(acctB, 'Bruno', 'coach')];
  });

  Future<SemanticsHandle> open(WidgetTester t, String who, String at) async {
    final semantics = t.ensureSemantics();
    await mountApp(t, as: who);
    t.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    appRouter(t).go(at);
    await settleApp(t, 20);
    expect(appPath(t), at, reason: 'premise: on $at');
    return semantics;
  }

  Future<void> close(WidgetTester t, SemanticsHandle s) async {
    s.dispose();
    await unmountApp(t, _server);
  }

  /// The one node a screen reader focuses for [label]: a button, with a
  /// tap, named [label].
  ///
  /// M18 · T-10 (test review): looked for only inside [within] (the bottom
  /// bar, or the Progress "+"), and required to be the only node with that
  /// name there, so the check cannot pass on a same-named node elsewhere on
  /// the screen ("Clients" is also a heading on the coach dashboard).
  void isNamedButton(WidgetTester t, String label,
      {bool? selected, Finder? within}) {
    final node = find.descendant(
        of: within ?? _bar, matching: find.bySemanticsLabel(label));
    expect(node, findsOneWidget, reason: 'premise: one node named "$label"');
    expect(
        t.getSemantics(node),
        isSemantics(
            label: label,
            isButton: true,
            hasTapAction: true,
            hasSelectedState: selected == null ? null : true,
            isSelected: selected),
        reason: 'THE defect: "$label" was not a named button');
  }

  testWidgets('the client bar: five buttons, the current one selected',
      (t) async {
    final s = await open(t, acctA, '/home');
    isNamedButton(t, 'Home', selected: true);
    for (final l in ['Workouts', 'Nutrition', 'Check-In', 'Connect']) {
      isNamedButton(t, l, selected: false);
    }
    await expectLater(t, meetsGuideline(labeledTapTargetGuideline));
    await close(t, s);
  });

  testWidgets(
      "the coach bar: the centre button is named for where it goes, and "
      'every destination is a button', (t) async {
    final s = await open(t, acctB, '/coach-dashboard');
    isNamedButton(t, 'Coach Directory');
    isNamedButton(t, 'Clients', selected: true);
    for (final l in ['Compliance', 'Programs', 'Check-ins']) {
      isNamedButton(t, l, selected: false);
    }
    await expectLater(t, meetsGuideline(labeledTapTargetGuideline),
        reason: 'THE defect: the centre button was a tappable, unnamed image');
    await close(t, s);
  });

  testWidgets('control: the coach centre button still goes to the directory',
      (t) async {
    final s = await open(t, acctB, '/coach-dashboard');
    await t.tap(find.descendant(
        of: _bar, matching: find.bySemanticsLabel('Coach Directory')));
    await settleApp(t);
    expect(appPath(t), '/coach-directory');
    await close(t, s);
  });

  testWidgets(
      'the coach centre button: its screen-reader outline is on the drawn '
      'logo', (t) async {
    // M18 · L-3 (lib review): the FAB is drawn 14 dp up (a paint transform)
    // inside the node, so the outline VoiceOver / TalkBack draws sat 14 dp
    // below the logo, over the bar.
    final s = await open(t, acctB, '/coach-dashboard');
    final node = find.descendant(
        of: _bar, matching: find.bySemanticsLabel('Coach Directory'));
    final drawn = find.descendant(
        of: _bar,
        matching: find.byWidgetPredicate((w) =>
            w is CustomPaint &&
            w.painter.runtimeType.toString() == '_FabArcPainter'));
    expect(drawn, findsOneWidget, reason: "premise: the FAB's ring is drawn");
    final off = t.getCenter(node) - t.getCenter(drawn);
    expect(off.distance, lessThan(0.5),
        reason: 'THE defect: the outline was ${off.dy.toStringAsFixed(1)} dp '
            'off the drawn FAB');
    await close(t, s);
  });

  testWidgets("Progress: the Weight tab's + is a button of its own, Log Weight",
      (t) async {
    final s = await open(t, acctA, '/progress');
    isNamedButton(t, 'Log Weight', within: _progressFab);
    await expectLater(t, meetsGuideline(labeledTapTargetGuideline),
        reason: 'THE defect: the whole tab panel was an unnamed tap');
    await t.tap(find.descendant(
        of: _progressFab, matching: find.bySemanticsLabel('Log Weight')));
    await settleApp(t);
    expect(find.text('Log Weight'), findsWidgets,
        reason: 'control: it still opens Log Weight');
    await close(t, s);
  });

  testWidgets("Train: History and Exercise Library are buttons", (t) async {
    final s = await open(t, acctA, '/train');
    for (final l in ['History', 'Exercise Library']) {
      expect(t.getSemantics(find.byTooltip(l)),
          isSemantics(tooltip: l, isButton: true, hasTapAction: true),
          reason: 'THE defect: "$l" was not a button');
    }
    await close(t, s);
  });

  testWidgets('Profile: Edit Profile is a button', (t) async {
    final s = await open(t, acctA, '/profile');
    isNamedButton(t, 'Edit Profile', within: find.byType(ProfileScreen));
    await close(t, s);
  });
}
