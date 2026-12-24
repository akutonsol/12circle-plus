import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/widgets/chip_strip.dart';
import 'package:circle_fitness/features/ai_coach/presentation/ai_coach_screen.dart';
import 'package:circle_fitness/features/ai_nutrition/presentation/meal_plan_screen.dart';
import 'package:circle_fitness/features/booking/presentation/booking_screen.dart';
import 'package:circle_fitness/features/checkins/presentation/checkin_screen.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:circle_fitness/features/goals/presentation/goals_screen.dart';
import 'package:circle_fitness/features/habits/presentation/habit_screen.dart';
import 'package:circle_fitness/features/profile/presentation/profile_screen.dart';
import 'package:circle_fitness/features/womens_health/presentation/womens_health_screen.dart';
import 'package:circle_fitness/features/workout/presentation/exercise_library_screen.dart';
import 'package:circle_fitness/features/workout/presentation/workout_list_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// Mission 26 · W4 · EA-I4-08 (TRIAGE_M26 §2, the B5 member-screen sites):
//  * New Goal › goal type (goals_screen.dart:602),
//  * New Habit › icon (habit_screen.dart:786, the emoji picker),
//  * Women's Health › Log symptoms (womens_health_screen.dart:357, several),
//  * AI Meal Plan › Plan Duration (meal_plan_screen.dart:165) and Dietary
//    Restrictions (:193, several),
//  * AI Coach › mode chips (ai_coach_screen.dart:304) and "Tell your coach"
//    › kind (:1437),
//  * Book a Session › coach chips (booking_screen.dart:629),
//  * Profile › Cancel Your Coach › reason (profile_screen.dart:1103; one of
//    several, tapped again it is cleared),
//  * Check-ins › day row (checkin_screen.dart:317),
//  * Workouts › filter tabs (workout_list_screen.dart:359),
//  * Exercise Library › muscle tabs (exercise_library_screen.dart:143).
// Each choice was drawn (a filled chip, a border, a check icon) and not said:
// no role and no selected state. Each now carries flags only (button,
// selected, and for a one-of choice inMutuallyExclusiveGroup), as M18 · NP-11
// and M26 · W1 do; its name stays its drawn text, and nothing drawn changes.
//
// MOCKED: support/member_switch_server.dart (member A signed in; the
// booking rows of booking_keeps_its_owner_test); the profile's coach card
// reads are overridden as profile_cancel_coach_reports_reason_test does.
// HOW TO SEE IT FAIL: the lib files from cplus-run/mission26/impl/W4/before/
// (logs/EA08_member_before.log).

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    // The Exercise Library's pictures (CachedNetworkImage) ask the platform
    // for a cache folder; a widget test has none: the question is left
    // unanswered, as m18_done_rate_nothing_to_rate_test leaves it.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) => Completer<Object?>().future);
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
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

  Future<void> mount(WidgetTester t, Widget home,
      {List<Override> overrides = const []}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 3000);
    addTearDown(t.view.reset);
    await t.pumpWidget(
        ProviderScope(overrides: overrides, child: MaterialApp(home: home)));
    await settle(t);
  }

  Future<void> unmount(WidgetTester t) async {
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

  testWidgets(
      'THE defect: New Goal › goal type says which is chosen, and it moves',
      (t) async {
    final semantics = t.ensureSemantics();
    await mount(t, const GoalsScreen());
    await t.tap(find.text('New Goal').first);
    await settle(t, 4);
    final loss = find.text('⚖️ Weight Loss');
    final gain = find.text('💪 Muscle Gain');
    expectChoice(t, loss, selected: true);
    expectChoice(t, gain, selected: false);
    await choose(t, gain);
    expectChoice(t, gain, selected: true);
    expectChoice(t, loss, selected: false);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets('THE defect: New Habit › icon says which is chosen, and it moves',
      (t) async {
    final semantics = t.ensureSemantics();
    await mount(t, const HabitScreen());
    await t.tap(find.text('Add your first habit'));
    await settle(t, 4);
    expect(find.text('New Habit'), findsOneWidget, reason: 'premise');
    final star = find.text('⭐');
    final drop = find.text('💧');
    expectChoice(t, star, selected: true);
    expectChoice(t, drop, selected: false);
    // Tapped where it is: scrolled to the strip's start (ensureVisible), the
    // first icon would leave the screen.
    await t.tap(drop);
    await settle(t, 2);
    expectChoice(t, drop, selected: true);
    expectChoice(t, star, selected: false);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      "THE defect: Women's Health › Log symptoms says which are chosen "
      '(several at once)', (t) async {
    final semantics = t.ensureSemantics();
    await mount(t, const WomensHealthScreen());
    await t.tap(find.text('Log symptoms'));
    await settle(t, 4);
    expect(find.text('How are you feeling?'), findsOneWidget,
        reason: 'premise');
    final cramps = find.text('Cramps');
    final headache = find.text('Headache');
    expectChoice(t, cramps, selected: false, oneOf: false);
    expectChoice(t, headache, selected: false, oneOf: false);
    await choose(t, cramps);
    await choose(t, headache);
    expectChoice(t, cramps, selected: true, oneOf: false);
    expectChoice(t, headache, selected: true, oneOf: false);
    await choose(t, cramps);
    expectChoice(t, cramps, selected: false, oneOf: false);
    expectChoice(t, headache, selected: true, oneOf: false);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: AI Meal Plan › Plan Duration says which is chosen; '
      'Dietary Restrictions say which are chosen (several at once)', (t) async {
    final semantics = t.ensureSemantics();
    await mount(t, const MealPlanScreen());
    final seven = find.text('7 days');
    final three = find.text('3 days');
    expectChoice(t, seven, selected: true);
    expectChoice(t, three, selected: false);
    await choose(t, three);
    expectChoice(t, three, selected: true);
    expectChoice(t, seven, selected: false);
    final vegan = find.text('Vegan');
    final halal = find.text('Halal');
    expectChoice(t, vegan, selected: false, oneOf: false);
    await choose(t, vegan);
    await choose(t, halal);
    expectChoice(t, vegan, selected: true, oneOf: false);
    expectChoice(t, halal, selected: true, oneOf: false);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: AI Coach › the mode chips and "Tell your coach" › kind '
      'say which is chosen, and it moves', (t) async {
    final semantics = t.ensureSemantics();
    await mount(t, const AICoachScreen());
    // The memory dialog's kinds (the Coaching surface it opens on).
    await t.tap(find.text('Add').first);
    await settle(t, 4);
    expect(find.text('Tell your coach'), findsOneWidget, reason: 'premise');
    final like = find.text('I like');
    final injury = find.text('Injury');
    expectChoice(t, like, selected: true);
    expectChoice(t, injury, selected: false);
    await choose(t, injury);
    expectChoice(t, injury, selected: true);
    expectChoice(t, like, selected: false);
    await t.tapAt(const Offset(5, 5)); // the dialog closes
    await settle(t, 4);
    expect(find.text('Tell your coach'), findsNothing, reason: 'premise');
    // The mode chips: drawn on the Conversation surface only (the title
    // also draws the mode chosen; the chips are in the strip under the tabs).
    await t.tap(find.text('Conversation'));
    await settle(t, 4);
    Finder chip(String s) => find.descendant(
        of: find.byType(SingleChildScrollView), matching: find.text(s));
    final general = chip('🤖 General');
    final workout = chip('💪 Workout');
    expect(general, findsOneWidget, reason: 'premise: the mode chips');
    expectChoice(t, general, selected: true); // the screen starts on General
    expectChoice(t, workout, selected: false);
    await choose(t, workout);
    expectChoice(t, workout, selected: true);
    expectChoice(t, general, selected: false);
    expectChoice(t, chip('🥗 Nutrition'), selected: false);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: Book a Session › the coach chips say which is chosen, and '
      'it moves', (t) async {
    final soon = DateTime.now().toUtc().add(const Duration(days: 2));
    Map<String, Object?> rel(String c) => {
          'coach_id': c,
          'status': 'active',
          'activated_at': '2026-10-01T00:00:00Z',
        };
    server.rows.addAll({
      'coach_client_relationships': {
        memberA: [rel('coach-a'), rel('coach-c')],
      },
      'public_profiles': {
        memberA: [
          {'id': 'coach-a', 'first_name': 'Avery', 'last_name': 'Stone'},
          {'id': 'coach-c', 'first_name': 'Casey', 'last_name': 'Moss'},
        ],
      },
      'coach_availability': {
        memberA: [
          {
            'id': 'slot-a',
            'coach_id': 'coach-a',
            'type': 'check_in',
            'duration_minutes': 30,
            'slot_time': soon.toIso8601String(),
          }
        ],
      },
    });
    final semantics = t.ensureSemantics();
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(500, 1600);
    addTearDown(t.view.reset);
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: BookingScreen())));
    await settle(t);
    final avery = find.text('Avery Stone').first;
    final casey = find.text('Casey Moss');
    expectChoice(t, avery, selected: true);
    expectChoice(t, casey, selected: false);
    await choose(t, casey);
    await settle(t);
    expectChoice(t, casey, selected: true);
    expectChoice(t, find.text('Avery Stone').first, selected: false);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: Cancel Your Coach › the reason says which is chosen; one '
      'of several, and tapped again it is cleared', (t) async {
    final semantics = t.ensureSemantics();
    await mount(
        t,
        Scaffold(
            body: SingleChildScrollView(
                child: MyCoachSection(onCoachCancelled: () {}))),
        overrides: [
          assignedCoachProvider.overrideWith((ref) async =>
              {'id': 'coach-a', 'first_name': 'Avery', 'last_name': 'Stone'}),
          clientRelationshipProvider.overrideWith((ref) async => null),
        ]);
    await t.tap(find.text('Cancel Coach'));
    await settle(t, 4);
    expect(find.text('Cancel Your Coach'), findsOneWidget, reason: 'premise');
    final fit = find.text('Not a good fit');
    final goals = find.text('Achieved my goals');
    expectChoice(t, fit, selected: false);
    expectChoice(t, goals, selected: false);
    await choose(t, fit);
    expectChoice(t, fit, selected: true);
    await choose(t, goals);
    expectChoice(t, goals, selected: true);
    expectChoice(t, fit, selected: false);
    await choose(t, goals);
    expectChoice(t, goals, selected: false);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: Check-ins › the day row says which day is chosen, and it '
      'moves', (t) async {
    final semantics = t.ensureSemantics();
    await mount(t, const CheckinScreen());
    // The week's dates, Monday first, as the screen draws them.
    final now = DateTime.now();
    final monday = DateTime(now.year, now.month, now.day - (now.weekday - 1));
    final dates = [
      for (var i = 0; i < 7; i++)
        DateTime(monday.year, monday.month, monday.day + i).day,
    ];
    final today = now.weekday - 1;
    final other = today == 0 ? 1 : 0;
    Finder day(int i) => find.text('${dates[i]}').first;
    expectChoice(t, day(today), selected: true);
    expectChoice(t, day(other), selected: false);
    await choose(t, day(other));
    expectChoice(t, day(other), selected: true);
    expectChoice(t, day(today), selected: false);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: Workouts › the filter tabs say which is chosen, and it '
      'moves', (t) async {
    final semantics = t.ensureSemantics();
    await mount(t, const WorkoutListScreen());
    final all = find.text('All');
    final strength = find.text('Strength').first;
    expectChoice(t, all, selected: true);
    expectChoice(t, strength, selected: false);
    await choose(t, strength);
    expectChoice(t, find.text('Strength').first, selected: true);
    expectChoice(t, all, selected: false);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: Exercise Library › the muscle tabs say which is chosen, '
      'and it moves', (t) async {
    final semantics = t.ensureSemantics();
    // No exercise rows from the server: the tabs are this test's.
    await mount(t, const ExerciseLibraryScreen(), overrides: [
      globalApprovedExercisesProvider
          .overrideWith((ref) async => const <ExerciseDetail>[]),
      myExercisesProvider.overrideWith((ref) async => const <ExerciseDetail>[]),
    ]);
    // The tabs' own texts (a chosen tab's exercises draw their group too).
    Finder tab(String s) =>
        find.descendant(of: find.byType(ChipStrip), matching: find.text(s));
    final all = tab('ALL');
    final chest = tab('CHEST');
    expectChoice(t, all, selected: true);
    expectChoice(t, chest, selected: false);
    await choose(t, chest);
    expectChoice(t, chest, selected: true);
    expectChoice(t, all, selected: false);
    semantics.dispose();
    await unmount(t);
  });
}
