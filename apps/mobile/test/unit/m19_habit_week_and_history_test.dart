import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:circle_fitness/features/coach/data/score_service.dart';
import 'package:circle_fitness/features/habits/domain/habit_provider.dart';
import 'package:circle_fitness/features/habits/domain/habit_row.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../support/member_switch_server.dart';

// Mission 19 · core sweep WN-1 and WN-2 (habits).
//
// WN-1. Every habit row said "0 of 7 this week" whatever the member did:
// both habit loaders built each habit with `completedDates: []`, and the tick
// and the slider never added today. `habit_row.dart` says the row's count "is
// `completedDates`, which the model already carries", and
// `getHabitStreaks` already read every completed day of the last 90 — and
// threw the days away after counting the streak.
//
// WN-2. That read was ONE request for all habits' 90 days, newest first:
// PostgREST answers at most 1000 rows (`read_all_rows.dart`, which names "a
// streak" as what such a cut-off list gets wrong). With 12 habits done every
// day (1,080 rows) the oldest days were dropped without a sign, and a 90-day
// streak counted short.
//
// MOCKED: MemberSwitchServer (the real services and auth client); the 90-day
// habit_logs read is answered as PostgREST would: at most 1000 rows, paged by
// `offset` / `limit`.
// HOW TO SEE IT FAIL: habit_provider.dart and coach_program_service.dart from
// cplus-run/mission19/before_copies/batch5/.

String _ymd(DateTime d) => '${d.year.toString().padLeft(4, '0')}-'
    '${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

DateTime _daysAgo(int n) {
  final now = DateTime.now();
  return DateTime(now.year, now.month, now.day - n);
}

/// PostgREST's `max_rows` for the 90-day history read; other reads as before.
class _Server extends MemberSwitchServer {
  /// The member's completed and not-completed logs, newest first.
  List<Map<String, Object?>> history = [];
  int historyReads = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final q = request.url.queryParameters;
    if (request.method == 'GET' &&
        request.url.path.endsWith('/habit_logs') &&
        (q['logged_date'] ?? '').startsWith('gte.')) {
      historyReads++;
      final offset = int.tryParse(q['offset'] ?? '') ?? 0;
      final limit = int.tryParse(q['limit'] ?? '') ?? 1000;
      final page =
          history.skip(offset).take(limit < 1000 ? limit : 1000).toList();
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(page))), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

void main() {
  final server = _Server();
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
    server.history = [];
    server.historyReads = 0;
    SharedPreferences.setMockInitialValues({});
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  Future<void> until(bool Function() done, String what) async {
    final clock = Stopwatch()..start();
    while (!done()) {
      if (clock.elapsed > const Duration(seconds: 10)) fail('never: $what');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  Future<LiveHabitNotifier> loaded() async {
    final n = LiveHabitNotifier(CoachProgramService(), ScoreService());
    addTearDown(n.dispose);
    await until(() => n.state.hasValue, 'the habits');
    return n;
  }

  Map<String, Object?> log(String habit, int daysAgo, {bool done = true}) => {
        'id': '$habit-$daysAgo',
        'habit_id': habit,
        'logged_date': _ymd(_daysAgo(daysAgo)),
        'completed': done,
      };

  test('a habit done 3 of the last 7 days says "3 of 7 this week"', () async {
    server.rows['client_habits'] = {
      memberA: [
        {'id': 'a1', 'name': 'Walk', 'target_value': 1},
        {'id': 'a2', 'name': 'Read', 'target_value': 1},
      ],
    };
    // a1: done 1, 2 and 4 days ago, not done 3 days ago; a2: never.
    server.history = [
      log('a1', 1),
      log('a1', 2),
      log('a1', 3, done: false),
      log('a1', 4),
      log('a1', 20),
    ];
    final n = await loaded();
    final a1 = n.state.value!.firstWhere((h) => h.id == 'a1');
    final a2 = n.state.value!.firstWhere((h) => h.id == 'a2');
    expect(weekLine(a1.completedDates), '3 of 7 this week',
        reason: 'THE defect: every row said "0 of 7 this week"');
    expect(weekLine(a2.completedDates), '0 of 7 this week');
    expect(a1.currentStreak, 2,
        reason: 'as before: yesterday and the day '
            'before (3 days ago was not done)');
    expect(reported, isEmpty);
  });

  test('ticking today counts today; unticking takes it back', () async {
    server.rows['client_habits'] = {
      memberA: [
        {'id': 'a1', 'name': 'Walk', 'target_value': 1},
      ],
    };
    server.history = [log('a1', 1)];
    final n = await loaded();
    String line() =>
        weekLine(n.state.value!.firstWhere((h) => h.id == 'a1').completedDates);
    expect(line(), '1 of 7 this week', reason: 'premise: yesterday');
    expect(await n.toggleComplete('a1'), isTrue);
    expect(line(), '2 of 7 this week',
        reason: 'today was done and the row did not count it');
    expect(await n.toggleComplete('a1'), isTrue);
    expect(line(), '1 of 7 this week');
  });

  test('a counted habit reaching its target today counts today', () async {
    server.rows['client_habits'] = {
      memberA: [
        {'id': 'a1', 'name': 'Water', 'target_value': 4, 'unit': 'glasses'},
      ],
    };
    final n = await loaded();
    String line() =>
        weekLine(n.state.value!.firstWhere((h) => h.id == 'a1').completedDates);
    expect(await n.updateValue('a1', 2), isTrue);
    expect(line(), '0 of 7 this week', reason: 'short of the target');
    expect(await n.updateValue('a1', 4), isTrue);
    expect(line(), '1 of 7 this week');
    expect(await n.updateValue('a1', 3), isTrue);
    expect(line(), '0 of 7 this week', reason: 'back below the target');
  });

  test('12 habits done every day for 90 days: the streak is not cut short',
      () async {
    server.rows['client_habits'] = {
      memberA: [
        for (var h = 0; h < 12; h++)
          {'id': 'h$h', 'name': 'Habit $h', 'target_value': 1},
      ],
    };
    // Newest first, as the read orders them: 1,080 rows.
    server.history = [
      for (var d = 0; d < 90; d++)
        for (var h = 0; h < 12; h++) log('h$h', d),
    ];
    final n = await loaded();
    for (final h in n.state.value!) {
      expect(h.currentStreak, 90,
          reason: 'THE defect: rows past the first 1000 were dropped, so the '
              "oldest days were missing from ${h.name}'s streak");
    }
    expect(server.historyReads, 2, reason: 'read in two pages');
  });

  test('control: a short history is read in one request', () async {
    server.rows['client_habits'] = {
      memberA: [
        {'id': 'a1', 'name': 'Walk', 'target_value': 1},
      ],
    };
    server.history = [log('a1', 0), log('a1', 1)];
    final n = await loaded();
    expect(n.state.value!.single.currentStreak, 2);
    expect(server.historyReads, 1);
  });
}
