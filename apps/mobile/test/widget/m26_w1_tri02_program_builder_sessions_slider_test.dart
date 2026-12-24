import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/presentation/dynamic_program_builder_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;

import '../support/row_checking_postgrest.dart';

// Mission 26 · W1 · M26-TRI-02 (TRIAGE_M26 §5; the EA-I4-09 class): Program
// Builder's "Sessions / week" slider runs 2-6, and the screen draws the value
// beside it as a bare figure (`Text('$_frequency')`). With no
// `semanticFormatterCallback`, a screen reader announced Slider's default, a
// percentage of the track: 3 sessions was "25%", 6 was "100%". It now says
// the figure the screen draws for that value ('${v.round()}', the same text
// as `Text('$_frequency')`, since the slider sets `_frequency = v.round()`),
// and its next / previous values likewise. No new word: the figure only, as
// drawn; the label "Sessions / week" is unchanged.
//
// Harness: the real screen, signed in as a coach (m24_nf02's overrides).
// HOW TO SEE IT FAIL: dynamic_program_builder_screen.dart from
// cplus-run/mission26/impl/W1/before/ (logs/TRI02_before.log).

const _uid = '00000000-0000-4000-8000-0000000c2602';

/// The slider's own semantics node: the one its render object makes (a
/// boundary), not the focus/mouse wrappers' above it, whose value is empty
/// (m25_w6_ea09_slider_semantic_values_test's helper).
SemanticsData _slider(WidgetTester t) => t
    .getSemantics(find.descendant(
        of: find.byType(Slider),
        matching: find.byWidgetPredicate(
            (w) => w.runtimeType.toString() == '_SliderRenderObjectWidget')))
    .getSemanticsData();

void main() {
  final server = RowCheckingPostgrest(_uid);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(server.reset);

  Future<void> open(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 3000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(User(
            id: _uid,
            appMetadata: const {},
            userMetadata: const {},
            aud: 'authenticated',
            createdAt: '2026-11-01T00:00:00Z')),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
        coachProgramServiceProvider.overrideWithValue(CoachProgramService()),
        myProgramsProvider.overrideWith((ref) async => const []),
      ],
      child: const MaterialApp(home: DynamicProgramBuilderScreen()),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
    }
    expect(find.text('Sessions / week'), findsOneWidget, reason: 'premise');
  }

  /// Moves the slider to [v] as a drag would (its own onChanged).
  Future<void> setTo(WidgetTester t, double v) async {
    t.widget<Slider>(find.byType(Slider)).onChanged!(v);
    await t.pump();
  }

  /// The figure drawn beside the slider.
  String drawn(WidgetTester t) => t
      .widget<Text>(find.descendant(
          of: find
              .ancestor(of: find.byType(Slider), matching: find.byType(Row))
              .first,
          matching: find.byType(Text)))
      .data!;

  testWidgets('THE defect: the midpoint (the default, 4) says "4", as drawn',
      (t) async {
    final handle = t.ensureSemantics();
    await open(t);
    expect(drawn(t), '4', reason: 'premise: drawn');
    final s = _slider(t);
    expect(s.value, '4', reason: 'M26-TRI-02: announced as "50%"');
    expect(s.increasedValue, '5');
    expect(s.decreasedValue, '3');
    handle.dispose();
  });

  testWidgets('THE defect: the minimum (2) says "2", as drawn', (t) async {
    final handle = t.ensureSemantics();
    await open(t);
    await setTo(t, 2);
    expect(drawn(t), '2', reason: 'premise: drawn');
    final s = _slider(t);
    expect(s.value, '2', reason: 'M26-TRI-02: announced as "0%"');
    expect(s.increasedValue, '3');
    handle.dispose();
  });

  testWidgets('THE defect: the maximum (6) says "6", as drawn', (t) async {
    final handle = t.ensureSemantics();
    await open(t);
    await setTo(t, 6);
    expect(drawn(t), '6', reason: 'premise: drawn');
    final s = _slider(t);
    expect(s.value, '6', reason: 'M26-TRI-02: announced as "100%"');
    expect(s.decreasedValue, '5');
    handle.dispose();
  });

  testWidgets('THE defect: 3 says "3", not "25%"', (t) async {
    final handle = t.ensureSemantics();
    await open(t);
    await setTo(t, 3);
    expect(drawn(t), '3', reason: 'premise: drawn');
    expect(_slider(t).value, '3');
    handle.dispose();
  });

  testWidgets('control: the label and the range are unchanged', (t) async {
    await open(t);
    final slider = t.widget<Slider>(find.byType(Slider));
    expect(
        [slider.min, slider.max, slider.divisions, slider.value], [2, 6, 4, 4]);
    expect(slider.label, '4');
  });
}
