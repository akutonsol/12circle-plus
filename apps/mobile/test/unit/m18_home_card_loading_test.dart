// Mission 18 · CH-2: Home's (and Activity's) Today card said "No session
// assigned for today" while the plan was still being read.
//
// `homeSession` returns an empty `HomeSession` for a read in flight, and
// `emptyLine` said 'No session assigned for today' unless `failed`: on a slow
// network a client with a session today was told they had none, then the
// card flipped to the real session. The domain file's own rule is that
// loading is "not an empty plan, and not a failure either" (three different
// facts), and F-15 (DD-F4) shows a read in flight as '—', never as an empty
// answer. home_session_card_test.dart's "LOADING is neither" checked only
// `title` and `failed`, so the wrong line passed.
//
// HOW TO SEE IT FAIL: run against cb3b883's home_session_card.dart: the
// loading line is 'No session assigned for today' (and `loading` does not
// exist).
import 'package:circle_fitness/features/home/domain/home_session_card.dart';
import 'package:circle_fitness/features/workout/data/models/workout_model.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final today = DateTime(2026, 11, 10, 9);

  test('a read in flight says nothing about the plan', () {
    final s =
        homeSession(const AsyncValue<List<Workout>>.loading(), now: today);
    expect(s.loading, isTrue);
    expect(s.emptyLine, isNot('No session assigned for today'),
        reason: 'THE defect: an unfinished read was stated as "no session"');
    expect(s.emptyLine, '—');
    expect(s.failed, isFalse);
    expect(s.canBegin, isFalse);
  });

  test('a failed read still says so', () {
    final s = homeSession(
        AsyncValue<List<Workout>>.error(Exception('net'), StackTrace.empty),
        now: today);
    expect(s.loading, isFalse);
    expect(s.emptyLine, "Couldn't load your plan");
  });

  test('an answered empty plan still says there is none', () {
    final s = homeSession(const AsyncValue<List<Workout>>.data([]), now: today);
    expect(s.loading, isFalse);
    expect(s.emptyLine, 'No session assigned for today');
  });
}
