import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/presentation/widgets/coach_focus_section.dart';
import 'package:circle_fitness/features/exercise_database/presentation/widgets/coach_voice.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/fake_coach_audio.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · W1 · M26-TRI-01 (TRIAGE_M26 §5), Coach Focus's part: the
// coach's voice note was handed to its player with `voice_duration_ms` read
// `as num?`, on the section's card (coach_focus_section.dart:389) and in the
// "Coach this exercise" sheet (:662). A value that is not a JSON number (a
// string such as "12000" or PostgREST's "NaN", or any other non-number) threw
// a TypeError in build: the coach's whole card, or the sheet, was lost.
// Both are now read with `finiteNumberOrNull` (the NUM-08 / TIDY2
// convention): a numeric string is its number; anything else is the
// existing missing value (no duration: the player learns it from the file),
// recorded. A JSON number is read exactly as before.
//
// Reachability today is low: the column is an `int` (migration 099), sent as
// a JSON number by the table read and by `resolve_exercise_media` (099/116).
//
// MOCKED: support/coach_tools_server.dart (the real auth client; the coach's
// own `coach_exercise_media` row) and support/fake_coach_audio.dart.
// HOW TO SEE IT FAIL: coach_focus_section.dart from
// cplus-run/mission26/impl/W1/before/ (logs/TRI01_before.log).

void main() {
  final server = CoachToolsServer();
  final audio = FakeCoachAudio();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    audio.install();
    server.tables['user_profiles'] = [
      {'id': memberA, 'role': 'coach'},
    ];
  });
  tearDown(() {
    resetFailureSink();
    audio.uninstall();
  });

  List<String> notFinite() => [
        for (final f in reported)
          if (f.origin == 'finiteNumberOrNull') f.error.toString()
      ];

  /// The section for coach A, whose voice note's duration is [ms].
  Future<void> mount(WidgetTester t, Object? ms) async {
    server.tables['coach_exercise_media'] = [
      {
        'coach_id': memberA,
        'exercise_id': 'ex-1',
        'focus': ['A brace'],
        'note': 'A note',
        'voice_url': 'voice/a.m4a',
        'voice_duration_ms': ms,
      },
    ];
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2600);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(
            home: Scaffold(
                body: SingleChildScrollView(
                    child: CoachFocusSection(exerciseId: 'ex-1'))))));
    await settleReal(t);
  }

  List<int?> durations(WidgetTester t) => [
        for (final p
            in t.widgetList<CoachVoicePlayer>(find.byType(CoachVoicePlayer)))
          p.durationMs
      ];

  Future<void> openSheet(WidgetTester t) async {
    await t.tap(find.text('Edit'));
    await settleReal(t);
    expect(find.text('Coach this exercise'), findsOneWidget,
        reason: 'premise: the sheet is open');
  }

  for (final (name, value) in [
    ('PostgREST\'s "NaN"', 'NaN' as Object),
    ('the string "long"', 'long'),
    ('a bool (true)', true),
  ]) {
    testWidgets(
        'THE defect: a voice_duration_ms that is $name is no duration '
        '(recorded); the card and the sheet build', (t) async {
      await mount(t, value);
      expect(t.takeException(), isNull,
          reason: 'M26-TRI-01: $value as num? threw in build '
              '(coach_focus_section:389)');
      expect(find.text('A brace'), findsOneWidget, reason: 'the card');
      expect(durations(t), [null]);
      await openSheet(t);
      expect(t.takeException(), isNull,
          reason: 'M26-TRI-01: $value as num? threw in build '
              '(coach_focus_section:662)');
      expect(durations(t), [null, null], reason: 'the card and the sheet');
      expect(notFinite(), isNotEmpty);
      expect(
          notFinite(),
          everyElement(
              allOf(contains('voice_duration_ms'), contains('$value'))));
      await unmountAll(t);
    });
  }

  testWidgets(
      'THE defect: a numeric string "12000" is 12000 ms, nothing recorded',
      (t) async {
    await mount(t, '12000');
    expect(t.takeException(), isNull);
    expect(durations(t), [12000]);
    await openSheet(t);
    expect(t.takeException(), isNull);
    expect(durations(t), [12000, 12000]);
    expect(notFinite(), isEmpty);
    await unmountAll(t);
  });

  testWidgets('CONTROL: 12000 is 12000 ms, as before', (t) async {
    await mount(t, 12000);
    expect(durations(t), [12000]);
    await openSheet(t);
    expect(durations(t), [12000, 12000]);
    expect(notFinite(), isEmpty);
    await unmountAll(t);
  });

  testWidgets('CONTROL: no duration is none, as before', (t) async {
    await mount(t, null);
    expect(durations(t), [null]);
    await openSheet(t);
    expect(durations(t), [null, null]);
    expect(notFinite(), isEmpty);
    await unmountAll(t);
  });
}
