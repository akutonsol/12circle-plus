import 'package:circle_fitness/features/habits/domain/habit_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 26 · FIXR4 · F1: reading the habits again in place must not make a
// list that was never read (its first read comes later). A separate file: it
// names `rereadLiveHabits`, which the BASE lib does not have, so it has no
// fail-first; the mutant `F1_reads_unread_list` shows it can fail.
void main() {
  test('a list never read is not made by the re-read', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    rereadLiveHabits(container);
    expect(container.exists(liveHabitNotifierProvider), isFalse);
  });
}
