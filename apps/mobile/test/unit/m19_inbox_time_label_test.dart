import 'package:circle_fitness/features/messaging/presentation/messaging_screen.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 19 · core sweep MP-1 · the inbox called a message from two
// calendar days ago "Yesterday".
//
// The Messages inbox tile counted days in elapsed 24-hour blocks: a last
// message at Monday 22:00 read on Wednesday 07:00 (33 h) was "Yesterday",
// and Monday 23:00 read on Thursday 01:00 (50 h) was "2d ago". Under 24 h
// the tile says elapsed time ("5h ago"), which is right; from 24 h on, the
// day words are now local calendar days, as `workoutDaysAgo` counts them
// (workout_day.dart: "'Today' measured in elapsed hours …").
//
// The label was extracted to `inboxTimeLabel` first with its old body
// (cplus-run/mission19/before_copies/mp1/messaging_screen.dart.refactor_only)
// so this test could fail against the old behaviour.
// HOW TO SEE IT FAIL: that refactor-only copy.

void main() {
  String at(DateTime last, DateTime now) => inboxTimeLabel(last, now: now);

  test('two calendar days ago is not "Yesterday" (33 h, two midnights)', () {
    expect(at(DateTime(2026, 12, 7, 22), DateTime(2026, 12, 9, 7)), '2d ago',
        reason: 'THE defect: Monday 22:00 read on Wednesday 07:00');
    expect(at(DateTime(2026, 12, 7, 23, 30), DateTime(2026, 12, 9, 0, 15)),
        '2d ago');
  });

  test('three calendar days ago is "3d ago" (50 h)', () {
    expect(at(DateTime(2026, 12, 7, 23), DateTime(2026, 12, 10, 1)), '3d ago');
  });

  test('control: one calendar day ago is "Yesterday" (30 h, one midnight)', () {
    expect(
        at(DateTime(2026, 12, 7, 10), DateTime(2026, 12, 8, 16)), 'Yesterday');
  });

  test('control: under 24 h stays elapsed time, across midnight too', () {
    expect(at(DateTime(2026, 12, 7, 23), DateTime(2026, 12, 8, 22)), '23h ago');
    expect(
        at(DateTime(2026, 12, 8, 21, 55), DateTime(2026, 12, 8, 22)), '5m ago');
    expect(
        at(DateTime(2026, 12, 8, 22), DateTime(2026, 12, 8, 22, 0, 30)), 'now');
  });

  test('24 h or more within one local date (a 25-hour DST day) is hours', () {
    // America/New_York falls back on 2026-11-01: 00:05 to 23:59 that day is
    // 24 h 54 min, one date. In a zone without DST it is 23 h 54 min. Either
    // way the label is the elapsed hours, never "Yesterday" (run in the New
    // York gate: post/mp/mut_mp1_dst_arm_yesterday.ny.log).
    final last = DateTime(2026, 11, 1, 0, 5),
        now = DateTime(2026, 11, 1, 23, 59);
    expect(at(last, now), '${now.difference(last).inHours}h ago');
  });

  test('a week and more counts calendar days', () {
    expect(at(DateTime(2026, 11, 30, 23), DateTime(2026, 12, 8, 1)), '8d ago');
  });
}
