// Mission 23 · P3 · D-13: a counted habit's slider stored an in-between value.
//
// The card's slider calls `LiveHabitNotifier.updateValue` on every step of a
// drag, and each call sent its own upsert of the same (habit_id, logged_date)
// row at once. Whichever answered last was what the row kept — a drag to 3
// could leave 1 stored while the card showed 3 — and a step that failed put
// back the value from before THAT step, over a newer one that saved.
//
// Now a habit's values are written one at a time: while one is in flight the
// newest value waits behind it (replacing any older one not yet sent), so the
// last value asked for is the last one written. Only the newest value's
// failure puts the habit back — to what last saved — and only it says "not
// saved"; a value replaced by a newer one answers true (the newer one's
// outcome is what is said).
//
// A value that waited is sent only while its member is still signed in:
// `logHabit` writes as whoever is signed in when it is sent, so a value
// queued behind A's write and sent after B signed in would be stored as B's
// (review note HB-1). And a series that ended in a failure lets the next
// value through (HB-2).
//
// Harness: two members on the real auth client (member_switch_server.dart,
// as m18_habit_value_awards_test.dart), signed in as A. Most tests use a
// habit service whose `logHabit` answers only when the test says so, newest
// first; the account-switch test uses the real service against the server,
// holding A's write as habits_keep_their_owner_test.dart does. MOCKED.
// HOW TO SEE IT FAIL: habit_provider.dart from the worktree before M23
// (logs/d13_before.wt.log): 1 is stored, and the habit is put back. HB-1/HB-2:
// followup/ mutants (the waiting value's owner check removed; a failed series
// not released).
import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:circle_fitness/features/coach/data/score_service.dart';
import 'package:circle_fitness/features/habits/domain/habit_provider.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import '../support/member_switch_server.dart';

const _id = '11111111-1111-4111-8111-11111111d013';

/// A habit service whose writes answer when [answer] says, newest first —
/// the order a slow network can give.
class _Habits extends CoachProgramService {
  _Habits({required this.target});
  final int target;

  /// Every value sent, in order.
  final written = <int>[];

  /// What the row holds: the value of the last write that landed.
  int? stored;

  final _pending = <(int, Completer<void>)>[];

  @override
  Future<List<Map<String, dynamic>>> getMyHabits() async => [
        {
          'id': _id,
          'name': 'Glasses',
          'emoji': '💧',
          'category': 'health',
          'target_value': target,
          'unit': 'glasses',
        },
      ];
  @override
  Future<List<Map<String, dynamic>>> getTodayHabitLogs() async => const [];
  @override
  Future<Map<String, int>> getHabitStreaks() async => const {};
  @override
  Future<Map<String, ({Set<String> days, int streak})>>
      getHabitHistory() async => const {};

  @override
  Future<void> logHabit(String habitId,
      {double value = 1, bool completed = true}) {
    final c = Completer<void>();
    written.add(value.toInt());
    _pending.add((value.toInt(), c));
    return c.future;
  }

  /// Answers every write sent, newest first, until none is left (a write
  /// sent meanwhile is answered too). A value [fails] says fails.
  Future<void> answer({bool Function(int value)? fails}) async {
    await _turns();
    while (_pending.isNotEmpty) {
      final now = [..._pending.reversed];
      _pending.clear();
      for (final (v, c) in now) {
        if (fails?.call(v) ?? false) {
          c.completeError(
              const PostgrestException(message: 'offline', code: '500'));
        } else {
          stored = v;
          c.complete();
        }
        await _turns();
      }
    }
  }
}

Future<void> _turns() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _Score extends ScoreService {
  int awards = 0;
  @override
  Future<void> addHabitPoints(int completed, int total) async => awards++;
}

Future<void> _until(bool Function() done, String what) async {
  final clock = Stopwatch()..start();
  while (!done()) {
    if (clock.elapsed > const Duration(seconds: 10)) fail('never: $what');
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

Future<LiveHabitNotifier> _loaded(_Habits svc, [_Score? score]) async {
  final n = LiveHabitNotifier(svc, score ?? _Score());
  addTearDown(n.dispose);
  for (var i = 0; i < 50 && !n.state.hasValue; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(n.state.hasValue, isTrue, reason: 'premise: loaded');
  return n;
}

int _shown(LiveHabitNotifier n) => n.state.requireValue.single.currentValue;

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dexterous.com/flutter/local_notifications'),
            (call) async => call.method == 'initialize' ? true : null);
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    SharedPreferences.setMockInitialValues({});
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  test('a drag to 3 answered newest first: 3 is what is stored and shown',
      () async {
    final svc = _Habits(target: 8);
    final n = await _loaded(svc);
    final results = [
      for (final v in [1, 2, 3]) n.updateValue(_id, v)
    ];
    expect(_shown(n), 3, reason: 'premise: shown at once');
    await svc.answer();
    expect(await Future.wait(results), [true, true, true]);
    expect(svc.stored, 3,
        reason: 'THE defect: an in-between value landed last');
    expect(svc.written.last, 3, reason: 'the last value sent is the newest');
    expect(_shown(n), 3);
  });

  test(
      'an earlier step failing while the newest saves: nothing put back, '
      'nothing said', () async {
    final svc = _Habits(target: 8);
    final n = await _loaded(svc);
    final results = [
      for (final v in [1, 2, 3]) n.updateValue(_id, v)
    ];
    await svc.answer(fails: (v) => v == 1);
    expect(svc.stored, 3,
        reason: 'THE defect: an in-between value landed last');
    expect(_shown(n), 3,
        reason: 'THE defect: the failed step put back 0 over a saved 3');
    expect(await Future.wait(results), [true, true, true],
        reason: 'the newest saved: there is nothing to tell the member');
  });

  test('the newest failing: put back to what last saved, said once', () async {
    final svc = _Habits(target: 8);
    final n = await _loaded(svc);
    final results = [
      for (final v in [1, 2, 3]) n.updateValue(_id, v)
    ];
    await svc.answer(fails: (v) => v == 3);
    expect(svc.stored, 1);
    expect(_shown(n), svc.stored, reason: 'the card shows what the row holds');
    expect(await Future.wait(results), [true, true, false]);
  });

  test(
      'control: one value that fails is put back and said; the next value '
      'after it is sent and stored', () async {
    final svc = _Habits(target: 8);
    final n = await _loaded(svc);
    final result = n.updateValue(_id, 5);
    await svc.answer(fails: (_) => true);
    expect(await result, isFalse);
    expect(_shown(n), 0);
    expect(svc.stored, isNull);

    // HB-2: the failed series let go of the habit.
    final next = n.updateValue(_id, 2);
    await svc.answer();
    expect(svc.written, [5, 2], reason: 'the value after a failure is sent');
    expect(svc.stored, 2);
    expect(await next, isTrue);
    expect(_shown(n), 2);
  });

  test('reaching the target mid-drag: the newest stored, scored once',
      () async {
    final svc = _Habits(target: 4);
    final score = _Score();
    final n = await _loaded(svc, score);
    final results = [
      for (final v in [3, 4, 5]) n.updateValue(_id, v)
    ];
    await svc.answer();
    expect(await Future.wait(results), [true, true, true]);
    expect(svc.stored, 5);
    expect(n.state.requireValue.single.isCompletedToday, isTrue);
    expect(score.awards, 1);
  });

  test(
      "HB-1: a value waiting behind A's write when B signs in is not sent; "
      "A's is stored as A's, nothing as B, nothing said", () async {
    server.rows['client_habits'] = {
      memberA: [
        {'id': 'a8', 'name': 'Glasses', 'target_value': 8, 'unit': 'glasses'},
      ],
    };
    final n = LiveHabitNotifier(CoachProgramService(), _Score());
    addTearDown(n.dispose);
    await _until(() => n.state.hasValue, "A's habits");

    final hold = server.holds['POST habit_logs:$memberA'] = Completer<void>();
    final first = n.updateValue('a8', 3);
    await _until(() => server.writes('habit_logs').isNotEmpty, "A's write");
    final second = n.updateValue('a8', 4);
    await signInAs(memberB);
    hold.complete();

    expect(await first, isTrue);
    expect(await second, isTrue, reason: 'nothing is said to B');
    await _turns();
    final logs = server.writes('habit_logs').toList();
    expect(logs, hasLength(1),
        reason: "THE risk: A's waiting 4 was sent after B signed in");
    expect(
        (logs.single.who, logs.single.row['user_id'], logs.single.row['value']),
        (memberA, memberA, 3));
    expect(server.writes().where((w) => w.who == memberB), isEmpty,
        reason: 'nothing written as B');
    expect(
        reported.map((f) => f.origin), contains('LiveHabitNotifier.identity'));
  });
}
