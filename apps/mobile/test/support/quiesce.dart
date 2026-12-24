import 'package:flutter_test/flutter_test.dart';

// Mission 18 · R4-F10 · Waiting without a fixed sleep, for fakes that are not
// an OwnedRowsPostgrest (so `settled` cannot ask them whether they are idle).
//
// A fixed sleep (60 ms, 6 x 20 ms) is a race against machine load: when the
// process is not scheduled for that long, the timer is due before the turns
// that carry the answer, and a "read once" can be checked before the read.
// [quiesce] waits, as `settled` does, for [_stillRounds] rounds of event-loop
// TURNS (which take as long as they take) in which [activity] — a count that
// grows with everything the test watches: requests, reads, channel messages —
// did not move, AND for at least [_quietFloor] of real time since it last
// moved. It fails, naming [what], if the count is still moving after [_bound].
//
// M18 · T-3 (test review): the turns alone are zero-length timers, a few
// milliseconds of wall time; work behind a real-duration timer (a debounce, a
// retry, a `Future.delayed(ms)` in a fake) was not waited for, and a "read
// once" could pass before the second read landed. The floor waits for anything
// due within it, as the old fixed sleep did, while still never being cut short
// by machine load. It can still be passed by work due later than the floor:
// a test whose code has longer timers must wait for them itself.
//
// In real time only (a plain `test`, or inside `tester.runAsync`).

const _bound = Duration(seconds: 25);
const _turns = 20;
const _stillRounds = 8;
const _quietFloor = Duration(milliseconds: 100);

Future<void> quiesce(int Function() activity,
    {String what = 'activity'}) async {
  final clock = Stopwatch()..start();
  int? seen;
  var rounds = 0;
  var movedAt = Duration.zero;
  while (true) {
    for (var i = 0; i < _turns; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    final now = activity();
    if (now == seen) {
      rounds++;
    } else {
      rounds = 0;
      movedAt = clock.elapsed;
    }
    seen = now;
    if (rounds >= _stillRounds && clock.elapsed - movedAt >= _quietFloor) {
      return;
    }
    if (clock.elapsed > _bound) {
      fail('Not quiet after ${_bound.inSeconds} s: $what still moving '
          '(at $now).');
    }
  }
}
