import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import '../support/quiesce.dart';

// Mission 18 · T-3 (test review): `quiesce` waited for zero-length event-loop
// turns only, a few milliseconds of wall time, so work behind a real-duration
// timer (a 50 ms debounce, a retry) was not waited for and a "read once" could
// pass before the second read. It now also waits for 100 ms of real time since
// the count last moved.
// HOW TO SEE IT FAIL: test/support/quiesce.dart from
// cplus-run/mission18/before_copies/t3/ (failfirst/m18_t3_prefix.log).

void main() {
  test('a read due 50 ms later is waited for', () async {
    var reads = 0;
    Timer(const Duration(milliseconds: 50), () => reads++);
    await quiesce(() => reads, what: 'reads');
    expect(reads, 1,
        reason: 'THE defect: quiet turns passed before the timed read');
  });

  test('a count that keeps moving (every 30 ms) is waited out', () async {
    var reads = 0;
    var left = 4;
    void tick() {
      reads++;
      if (--left > 0) Timer(const Duration(milliseconds: 30), tick);
    }

    Timer(const Duration(milliseconds: 30), tick);
    await quiesce(() => reads, what: 'reads');
    expect(reads, 4, reason: 'THE defect: it returned between two timed reads');
  });

  // review_post PT-9: not a control (it fails on the old quiesce, 6.8 ms <
  // 100 ms): it checks the new floor.
  test('the floor: with nothing pending it still waits the floor', () async {
    final clock = Stopwatch()..start();
    await quiesce(() => 0);
    expect(
        clock.elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 100)));
  });
}
