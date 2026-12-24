import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 17 · M17-004c · a rest and its "+30s" extensions are the rest one
// set started — what stops with a workout — while each extension stays a new
// rest for the overtime charges (m16_rest_overtime_accounting_test). The
// widget evidence is test/widget/m17_end_after_extend_test.dart; this file
// cannot compile on the old code (`isSameRestOrExtended` did not exist).
//
// Pure functions. Not mocked.

void main() {
  final now = DateTime.now();

  test('a rest and its extensions, either path, however many', () {
    final rest = RestTimerState(now.add(const Duration(seconds: 40)), 60);
    final more = extendRest(rest, now).next;
    final overrun = extendRest(more, now.add(const Duration(minutes: 5))).next;
    expect(more.total, 90, reason: 'premise: the running path');
    expect(overrun.total, 30, reason: 'premise: the overrun path');
    expect(rest.isSameRestOrExtended(more), isTrue);
    expect(rest.isSameRestOrExtended(overrun), isTrue);
    expect(overrun.isSameRestOrExtended(rest), isTrue);
  });

  test('kept through charges', () {
    final rest = RestTimerState(now.subtract(const Duration(seconds: 5)), 60);
    final charged =
        chargeOvertimeStart(extendRest(rest, now).next).next.sawIntervals(2);
    expect(rest.isSameRestOrExtended(charged), isTrue);
  });

  test('control: another rest, or none, is not', () {
    final rest = RestTimerState(now, 60);
    expect(rest.isSameRestOrExtended(RestTimerState(now, 60)), isFalse);
    expect(rest.isSameRestOrExtended(null), isFalse);
  });

  test('control: an extension is still a different rest for the charges', () {
    final rest = RestTimerState(now, 60);
    final next = extendRest(rest, now).next;
    expect(next.isSameRest(rest), isFalse);
    expect(next.overtimeCharges, 0);
    expect(next.penalizedIntervals, 0);
  });
}
