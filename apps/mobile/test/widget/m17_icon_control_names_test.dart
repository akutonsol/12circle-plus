import 'package:circle_fitness/features/ai_coach/presentation/ai_coach_screen.dart';
import 'package:circle_fitness/features/ai_nutrition/presentation/ai_nutrition_screen.dart';
import 'package:circle_fitness/features/nutrition/domain/nutrition_provider.dart';
import 'package:circle_fitness/features/workout/presentation/active_workout_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-40 · three icon-only controls a screen reader announced
// nothing for, named with the wording the app already uses for the same
// control (A-G8's rule: no new product copy — the rest are listed for the
// owner, OD-M17-17 item 31):
//  * AI Coach, Conversation: the send button (ai_coach_screen.dart:370) —
//    "Send", as the chat's (chat_screen.dart, FIT-026).
//  * AI Nutrition Coach: the send button (ai_nutrition_screen.dart:455) —
//    "Send", likewise.
//  * Workout complete: the Overall and Energy stars (active_workout_screen.dart
//    _StarRow) — "1 star" … "5 stars", with the chosen one selected, as the
//    rating dialog's on Home (home_screen.dart, UX-6); the row's own label
//    ("Overall", "Energy") is said first, so the two rows are told apart.
// Found from the A-G8 guard's list (icon_control_naming_guard_test); its
// baseline falls with these.
//
// Harness: a signed-in member over the row-checking PostgREST; speech to text
// answered as the AI Nutrition tests do; the workout-complete dialog built
// directly. MOCKED.
// HOW TO SEE IT FAIL: the three files from
// cplus-run/mission17/before_copies/ux40/ (failfirst/m17_ux40_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f455d';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugin.csdcorp.com/speech_to_text'),
            (call) async => false);
  });

  Future<void> open(WidgetTester t, Widget home,
      {List<Override> overrides = const []}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(430, 2000);
    addTearDown(t.view.reset);
    await t.pumpWidget(
        ProviderScope(overrides: overrides, child: MaterialApp(home: home)));
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 6));
  }

  /// The one node named [label], a button.
  void namedButton(WidgetTester t, String label) {
    final f = find.bySemanticsLabel(label);
    expect(f, findsOneWidget, reason: 'THE defect: no "$label"');
    expect(t.getSemantics(f).flagsCollection.isButton, isTrue,
        reason: '"$label" is a button');
  }

  testWidgets('AI Coach, Conversation: the send button is "Send"', (t) async {
    final s = t.ensureSemantics();
    await open(t, const AICoachScreen());
    await t.tap(find.text('Conversation'));
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.byIcon(Icons.send_rounded), findsOneWidget,
        reason: 'premise: the composer is shown');
    namedButton(t, 'Send');
    await close(t);
    s.dispose();
  });

  testWidgets('AI Nutrition Coach: the send button is "Send"', (t) async {
    final s = t.ensureSemantics();
    await open(t, const AiNutritionScreen(), overrides: [
      nutritionGoalsProvider.overrideWith((ref) async =>
          {'calories': 2600, 'protein': 190, 'carbs': 300, 'fat': 90}),
    ]);
    expect(find.byIcon(Icons.send), findsOneWidget,
        reason: 'premise: the composer is shown');
    namedButton(t, 'Send');
    await close(t);
    s.dispose();
  });

  testWidgets(
      'Workout complete: each star is named, the chosen one selected, '
      'and a tap still rates', (t) async {
    final s = t.ensureSemantics();
    await open(
        t,
        Scaffold(
            body: SingleChildScrollView(
                child: WorkoutCompleteDialog(
                    title: 'Upper Body',
                    duration: '45:00',
                    calories: 320,
                    onDone: () {}))));
    expect(find.text('Overall'), findsOneWidget, reason: 'premise');
    expect(find.text('Energy'), findsOneWidget, reason: 'premise');
    for (final row in ['Overall', 'Energy']) {
      for (var i = 1; i <= 5; i++) {
        namedButton(t, '$row: ${i == 1 ? '1 star' : '$i stars'}');
      }
    }
    // A tap on Overall's fourth star rates 4, and says so.
    await t.tap(find.bySemanticsLabel('Overall: 4 stars'));
    await t.pump();
    expect(t.getSemantics(find.bySemanticsLabel('Overall: 4 stars')),
        isSemantics(isSelected: true));
    expect(t.getSemantics(find.bySemanticsLabel('Overall: 3 stars')),
        isSemantics(isSelected: false));
    expect(find.byIcon(Icons.star_rounded), findsNWidgets(4),
        reason: 'four stars filled, as before');
    await close(t);
    s.dispose();
  });
}
