import 'dart:ui' show CheckedState, Tristate;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

// Mission 26 · W4 · EA-I4-08 (TRIAGE_M26 §2, the B4 intake sites,
// intake_flow_screen.dart): every choice of the intake was drawn (a filled
// card, a border, a gradient, a check circle) and not said: no role and no
// selected state. The 13 sites:
//  * `_GlassCard` where it is a choice (Activity Level, Nutrition Goal,
//    Protein Confidence; a plain card stays plain),
//  * `_SelectionCard` (Primary Goal, Target Timeline, Experience: one of;
//    Activities: several),
//  * the height `cm`/`ft` and weight `kg`/`lb` toggles (the two `_opt`s),
//  * Training Frequency's day picker, `_LocationCard` (Training Location),
//  * Biggest Challenge's grid (several), `_genderChip` (Profile Info),
//  * Medical History's conditions and Injuries' affected areas (several),
//  * Lifestyle's average sleep, Dietary Restrictions (several),
//  * Consent's `_ConsentItem` (a check box: `checked`).
// Each now carries flags only (button and selected, inMutuallyExclusiveGroup
// for a one-of choice; `checked` for a consent item), as `_YesNoBtn` (M24 ·
// EA-I4-04) and M26 · W1 do. Its name stays its drawn text; nothing drawn
// changes.
//
// Harness: the real flow, signed in (support/row_checking_postgrest.dart);
// `_loadProgress` opens it on the stored `onboarding_step` (the PageView
// index), as intake_coaching_mode_large_text_test does.
// HOW TO SEE IT FAIL: intake_flow_screen.dart from
// cplus-run/mission26/impl/W4/before/ (logs/EA08_intake_before.log).

const _uid = '00000000-0000-4000-8000-0000000e0804';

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

  /// The flow, opened on PageView index [page].
  Future<void> open(WidgetTester t, int page) async {
    server.reads['user_profiles'] = {
      'id': _uid,
      'onboarding_step': page,
      'onboarding_complete': false,
    };
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1000, 4000);
    addTearDown(t.view.reset);
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: IntakeFlowScreen())));
    await settle(t);
    expect(t.widget<PageView>(find.byType(PageView)).controller!.page,
        page.toDouble(),
        reason: 'premise: the flow opened on page $page');
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  /// [text]'s node: a button whose selected state is [selected]; [oneOf]
  /// when it is one choice of several (m26_w1_ea08_*'s helper).
  void expectChoice(WidgetTester t, Finder text,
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
  }

  Future<void> choose(WidgetTester t, Finder text) async {
    await t.ensureVisible(text);
    await t.pump();
    await t.tap(text);
    await settle(t, 2);
  }

  /// One of several: [a] then [b] is chosen, and only the last one says so.
  /// [within]: the type of the toggle the two are drawn in, when the same
  /// text is drawn elsewhere too (the field's unit, the next page's toggle).
  Future<void> oneOf(WidgetTester t, String a, String b,
      {String? within}) async {
    // Within: the next page's toggle is built too (the PageView keeps it,
    // to the right of the screen); the page on screen comes first.
    Finder f(String s) => within == null
        ? find.text(s)
        : find
            .descendant(
                of: find.byWidgetPredicate(
                    (w) => w.runtimeType.toString() == within),
                matching: find.text(s))
            .first;
    if (within != null) {
      final r = t.getRect(f(a));
      expect(r.left >= 0 && r.right <= t.view.physicalSize.width, isTrue,
          reason: 'premise: the toggle found is the one on screen');
    }
    await choose(t, f(a));
    expectChoice(t, f(a), selected: true);
    expectChoice(t, f(b), selected: false);
    await choose(t, f(b));
    expectChoice(t, f(b), selected: true);
    expectChoice(t, f(a), selected: false);
  }

  /// Several: [a] and [b] both say so, and [a] tapped again is cleared.
  Future<void> several(WidgetTester t, String a, String b) async {
    expectChoice(t, find.text(a), selected: false, oneOf: false);
    await choose(t, find.text(a));
    await choose(t, find.text(b));
    expectChoice(t, find.text(a), selected: true, oneOf: false);
    expectChoice(t, find.text(b), selected: true, oneOf: false);
    await choose(t, find.text(a));
    expectChoice(t, find.text(a), selected: false, oneOf: false);
    expectChoice(t, find.text(b), selected: true, oneOf: false);
  }

  final oneOfPages = <(int, String, String, String)>[
    (1, 'Profile Info › gender (_genderChip)', 'Male', 'Female'),
    (5, 'Primary Goal (_SelectionCard)', 'Lose Fat', 'Build Muscle'),
    (7, 'Target Timeline (_SelectionCard)', '30 Days', '90 Days'),
    (8, 'Experience (_SelectionCard)', 'Beginner', 'Advanced'),
    (13, 'Activity Level (_GlassCard)', 'Beginner', 'Advanced'),
    (14, 'Training Frequency › days', '2', '5'),
    (15, 'Training Location (_LocationCard)', 'Home', 'Gym'),
    (16, 'Lifestyle › average sleep', '< 5 hrs', '7–8 hrs'),
    (17, 'Nutrition Goal (_GlassCard)', 'Fat Loss', 'Maintenance'),
    (19, 'Protein Confidence (_GlassCard)', 'Beginner', 'Advanced'),
  ];
  for (final (page, what, a, b) in oneOfPages) {
    testWidgets('THE defect: $what says which is chosen, and it moves',
        (t) async {
      final semantics = t.ensureSemantics();
      await open(t, page);
      await oneOf(t, a, b);
      semantics.dispose();
      await close(t);
    });
  }

  final toggles = <(int, String, String, String, String)>[
    (9, 'Height › cm / ft (_opt)', 'ft', 'cm', '_HeightUnitToggle'),
    (10, 'Weight › kg / lb (_opt)', 'lb', 'kg', '_WeightUnitToggle'),
  ];
  for (final (page, what, a, b, within) in toggles) {
    testWidgets('THE defect: $what says which is chosen, and it moves',
        (t) async {
      final semantics = t.ensureSemantics();
      await open(t, page);
      await oneOf(t, a, b, within: within);
      semantics.dispose();
      await close(t);
    });
  }

  final severalPages = <(int, String, String, String)>[
    (3, 'Medical History › conditions', 'Asthma', 'Knee Pain'),
    (6, 'Activities (_SelectionCard)', 'Running', 'Yoga'),
    (18, 'Dietary Restrictions', 'Vegan', 'Halal'),
    (20, 'Biggest Challenge (grid)', 'Consistency', 'Time'),
  ];
  for (final (page, what, a, b) in severalPages) {
    testWidgets('THE defect: $what says which are chosen (several at once)',
        (t) async {
      final semantics = t.ensureSemantics();
      await open(t, page);
      await several(t, a, b);
      semantics.dispose();
      await close(t);
    });
  }

  testWidgets(
      'THE defect: Injuries › affected areas say which are chosen (several '
      'at once)', (t) async {
    final semantics = t.ensureSemantics();
    await open(t, 4);
    await choose(t, find.text('Yes'));
    expect(find.text('AFFECTED AREAS'), findsOneWidget, reason: 'premise');
    await several(t, 'Knee', 'Back');
    semantics.dispose();
    await close(t);
  });

  testWidgets(
      'THE defect: Consent › each item says whether it is checked, and it '
      'changes', (t) async {
    final semantics = t.ensureSemantics();
    await open(t, 25);
    const first = 'I confirm that the information I have provided is '
        'accurate to the best of my knowledge.';
    final item = find.text(first);
    CheckedState checked() => t.getSemantics(item).flagsCollection.isChecked;
    expect(t.getSemantics(item).label, contains(first),
        reason: 'its name is its drawn text');
    expect(checked(), CheckedState.isFalse,
        reason: 'THE defect: the consent item had no checked state at all');
    await choose(t, item);
    expect(checked(), CheckedState.isTrue,
        reason: 'THE defect: checked and did not say so');
    await choose(t, item);
    expect(checked(), CheckedState.isFalse);
    semantics.dispose();
    await close(t);
  });

  testWidgets('control: a plain glass card is not a choice', (t) async {
    final semantics = t.ensureSemantics();
    await open(t, 19);
    const coachCard =
        '"This helps your coach know how much education to provide."';
    expect(find.text(coachCard), findsOneWidget, reason: 'premise');
    final node = t.getSemantics(find.text(coachCard));
    expect(node.flagsCollection.isButton, isFalse);
    expect(node.flagsCollection.isSelected, Tristate.none);
    semantics.dispose();
    await close(t);
  });
}
