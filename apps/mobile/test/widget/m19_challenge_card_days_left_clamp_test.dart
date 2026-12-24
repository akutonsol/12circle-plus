import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/presentation/widgets/challenge_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 19 · test gap (M18 report §E item 12) · the challenge card's
// days-left clamp was not exercised.
//
// M18 BK-3 clamped the card's "N days left" at 0, as its two siblings (the
// detail screen's "Days Left") already were. Through the Challenges screen
// the clamp is never reached: BK-3 also made a challenge past its end
// Completed (no count drawn), and on its last day `inDays` of a negative
// part-day is 0. The card itself is handed an Active challenge with an end
// date gone by here — a status that came from anywhere but the dates (the
// server's `challenges.status`, OD-M18-77) — so it must still not say "-3
// days left".
//
// The code is already fixed; the test is shown to guard it by a mutant
// that removes the clamp (post/testgaps/mut_clamp_removed.log).
//
// MOCKED: nothing; the card is built on its own.

Challenge _challenge(DateTime end) => Challenge(
      id: 'ch-1',
      title: 'Push week',
      description: '',
      type: ChallengeType.values.first,
      status: ChallengeStatus.active,
      startDate: end.subtract(const Duration(days: 30)),
      endDate: end,
      targetValue: 20,
      unit: 'sessions',
      myProgress: 4,
      participantCount: 12,
      leaderboard: const [],
      rewards: const [],
      badges: const [],
      isJoined: true,
      coachName: 'Sam',
      emoji: '🏆',
    );

void main() {
  Future<void> show(WidgetTester t, DateTime end) async {
    await t.binding.setSurfaceSize(const Size(500, 900));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
            home: Scaffold(
                body: ChallengeCard(challenge: _challenge(end), index: 0)))));
    await t.pump(const Duration(seconds: 2)); // the entrance animation
  }

  testWidgets('an Active card whose end has gone by says 0 days left',
      (t) async {
    await show(t, DateTime.now().subtract(const Duration(days: 3, hours: 1)));
    expect(find.text('Push week'), findsOneWidget, reason: 'premise');
    expect(find.text('0 days left'), findsOneWidget);
    expect(find.textContaining('-'), findsNothing,
        reason: 'THE defect (before BK-3): "-3 days left"');
  });

  testWidgets('control: days still to go are counted', (t) async {
    // Noon, five calendar days on: days left counts calendar days (M23
    // F-10), so "now + 5 days 1 hour" would read 6 after 23:00.
    final n = DateTime.now();
    await show(t, DateTime(n.year, n.month, n.day + 5, 12));
    expect(find.text('5 days left'), findsOneWidget);
  });
}
