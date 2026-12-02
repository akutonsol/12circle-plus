import 'dart:async';
import 'dart:io';

import 'package:circle_fitness/features/ai_coach/domain/ai_insights.dart';
import 'package:circle_fitness/features/ai_coach/presentation/ai_briefing_sheet.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/home/presentation/home_score_state.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// DD-F4 / DD-F5 (security & reliability run, 2026-12-02).
//
// Home's score card, the Wellness Pulse and the AI briefing read their inputs
// with `valueOrNull ?? 0`. A read still loading and a read that FAILED were drawn
// as 0 points, and the AI briefing turned them into advice ("No workout logged
// yet", "Fresh week ahead") for a member who may have done all of it.
// A genuine zero must still be zero; a read that is not in is never a number.

final _boom = Exception('network down');

List<Override> _reads({
  Future<Map<String, dynamic>> Function()? today,
  Future<Map<String, dynamic>?> Function()? myScore,
  Future<List<Map<String, dynamic>>> Function()? week,
}) =>
    [
      todayScoreProvider.overrideWith((ref) => (today ?? () async => <String, dynamic>{})()),
      myScoreProvider.overrideWith((ref) => (myScore ?? () async => null)()),
      weekScoresProvider.overrideWith((ref) => (week ?? () async => <Map<String, dynamic>>[])()),
      currentStreakProvider.overrideWith((ref) async => 0),
      assignedWorkoutsProvider.overrideWith((ref) async => const []),
      weeklyWorkoutCountProvider.overrideWith((ref) async => 0),
    ];

Future<ProviderContainer> _settled(List<Override> overrides) async {
  final c = ProviderContainer(overrides: overrides);
  addTearDown(c.dispose);
  // Subscribe, then let every read finish (or fail).
  for (final p in [
    aiDailyReadsProvider, aiWeeklyReadsProvider, aiProgressReadsProvider,
  ]) {
    c.listen(p, (_, __) {});
  }
  await pumpEventQueue();
  return c;
}

void main() {
  group('shownPoints / scoreSummaryLine (DD-F4)', () {
    int pick(int v) => v;
    test('a genuine zero is 0; a figure is the figure', () {
      expect(shownPoints(const AsyncData(0), pick), '0');
      expect(shownPoints(const AsyncData(37), pick), '37');
    });
    test('THE defect: loading and failed are never drawn as 0', () {
      expect(shownPoints(const AsyncLoading<int>(), pick), '—');
      expect(shownPoints(AsyncError<int>(_boom, StackTrace.empty), pick), '—');
    });
    test('a failed refresh does not re-show the older figure as current', () {
      final stale = AsyncError<int>(_boom, StackTrace.empty)
          .copyWithPrevious(const AsyncData(37));
      expect(stale.hasValue, isTrue, reason: 'premise: the error carries the old value');
      expect(shownPoints(stale, pick), '—');
    });
    test('a refresh in progress keeps showing the figure it has', () {
      final refreshing = const AsyncLoading<int>().copyWithPrevious(const AsyncData(37));
      expect(shownPoints(refreshing, pick), '37');
    });
    test('the cycle summary says a failed read', () {
      expect(scoreSummaryLine(AsyncError(_boom, StackTrace.empty)), "Couldn't load your score");
      expect(scoreSummaryLine(const AsyncLoading()), '—');
      expect(scoreSummaryLine(const AsyncData({'level': 3, 'rank': 'Gold', 'cycle_score': 120})),
          contains('Level 3'));
    });
  });

  group('AI insights from failed reads (DD-F5)', () {
    test("a failed today's-score read gives no advice and says failed", () async {
      final c = await _settled(_reads(today: () async => throw _boom));
      expect(c.read(aiDailyReadsProvider), InsightReads.failed);
      expect(c.read(aiDailySuggestionsProvider), isEmpty,
          reason: 'THE defect: "Train today / No workout logged yet" from a failed read');
      expect(c.read(aiProgressInsightProvider), isNull);
      expect(c.read(aiBriefingReadsProvider), InsightReads.failed);
    });

    test('a failed week read gives no weekly review', () async {
      final c = await _settled(_reads(week: () async => throw _boom));
      expect(c.read(aiWeeklyReadsProvider), InsightReads.failed);
      expect(c.read(aiWeeklyReviewProvider), isNull,
          reason: 'THE defect: "Fresh week ahead", 0 active days, from a failed read');
    });

    test('a read still loading gives no advice yet', () async {
      final never = Completer<Map<String, dynamic>>();
      final c = await _settled(_reads(today: () => never.future));
      expect(c.read(aiDailyReadsProvider), InsightReads.loading);
      expect(c.read(aiDailySuggestionsProvider), isEmpty);
    });

    test('control: a genuine zero day is still advised as one', () async {
      final c = await _settled(_reads());
      expect(c.read(aiBriefingReadsProvider), InsightReads.ready);
      expect(c.read(aiDailySuggestionsProvider).map((s) => s.title), contains('Train today'));
      expect(c.read(aiWeeklyReviewProvider)?.activeDays, 0);
      expect(c.read(aiProgressInsightProvider), isNotNull);
    });
  });

  group('widgets', () {
    testWidgets("Wellness Pulse: a failed read is said, with a retry that re-reads", (t) async {
      var calls = 0;
      await t.pumpWidget(ProviderScope(
        overrides: [
          todayScoreProvider.overrideWith((ref) async {
            calls++;
            throw _boom;
          }),
        ],
        child: MaterialApp(home: Scaffold(body: TodayActivityState(
          ready: (_) => const Text('RING 0 PTS')))),
      ));
      await t.pumpAndSettle();
      expect(find.text("Couldn't load today's activity."), findsOneWidget);
      expect(find.text('RING 0 PTS'), findsNothing, reason: 'THE defect: zeros drawn for a failed read');
      final before = calls;
      await t.tap(find.text('Try again'));
      await t.pumpAndSettle();
      expect(calls, before + 1);
    });

    testWidgets('Wellness Pulse: loading shows progress, not zeros', (t) async {
      final never = Completer<Map<String, dynamic>>();
      await t.pumpWidget(ProviderScope(
        overrides: [todayScoreProvider.overrideWith((ref) => never.future)],
        child: MaterialApp(home: Scaffold(body: TodayActivityState(
          ready: (_) => const Text('RING 0 PTS')))),
      ));
      await t.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('RING 0 PTS'), findsNothing);
    });

    testWidgets('Wellness Pulse: a genuine zero day draws the ring', (t) async {
      await t.pumpWidget(ProviderScope(
        overrides: [todayScoreProvider.overrideWith((ref) async => <String, dynamic>{})],
        child: MaterialApp(home: Scaffold(body: TodayActivityState(
          ready: (_) => const Text('RING 0 PTS')))),
      ));
      await t.pumpAndSettle();
      expect(find.text('RING 0 PTS'), findsOneWidget);
    });

    Future<void> openBriefing(WidgetTester t, List<Override> overrides) async {
      await t.pumpWidget(ProviderScope(
        overrides: overrides,
        child: MaterialApp(home: Scaffold(body: Builder(builder: (context) =>
            TextButton(onPressed: () => showAiBriefingSheet(context), child: const Text('open'))))),
      ));
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
    }

    testWidgets('AI briefing: a failed read is said, and no advice is given', (t) async {
      await openBriefing(t, _reads(today: () async => throw _boom));
      expect(find.text("Couldn't load your briefing."), findsOneWidget);
      expect(find.text('Train today'), findsNothing);
      expect(find.textContaining('Fresh week ahead'), findsNothing);
    });

    testWidgets('AI briefing control: a genuine zero day still gets its advice', (t) async {
      await openBriefing(t, _reads());
      expect(find.text("Couldn't load your briefing."), findsNothing);
      expect(find.text('Train today'), findsOneWidget);
    });
  });

  test("wiring: Home's score card, Pulse and AI card use the state-aware readers", () {
    final src = File('lib/features/home/presentation/home_screen.dart').readAsStringSync();
    expect(src, contains('shownPoints(ref.watch(myScoreProvider), cycleScoreOf)'));
    expect(src, contains('scoreSummaryLine(ref.watch(myScoreProvider))'));
    expect(src, contains('TodayActivityState(ready:'));
    expect(src, contains('ref.watch(aiBriefingReadsProvider)'));
    expect(src, isNot(contains('cycleScoreOf(ref.watch(myScoreProvider).valueOrNull)')));
  });
}
