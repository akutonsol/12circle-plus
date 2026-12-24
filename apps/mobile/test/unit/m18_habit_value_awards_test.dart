// Mission 18 · CH-1: a counted habit completed with the slider (or the +
// button) earned nothing.
//
// `toggleComplete` writes the habit log and then awards: daily_scores
// habits_points (`addHabitPoints`), `habit_complete`, `water_goal` for a
// water habit and `habits_all` for the last open habit of the day.
// `updateValue` wrote the same `completed: true` log once the value reached
// the target and awarded none of it, so the same fact earned points by one
// control and nothing by the other. Now a saved value that moves the habit
// from not done to done awards exactly what the tick awards; one that moves
// it back recounts the day as the untick does; a value that changes nothing
// about "done" awards nothing.
//
// Harness: awards_stay_with_their_member_test.dart's (the real services and
// auth client against MemberSwitchServer; the request log says whose token,
// which row, how many writes).
//
// HOW TO SEE IT FAIL: run against cb3b883's habit_provider.dart: no
// daily_scores or award_points write follows a value that reaches the target.
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:circle_fitness/features/coach/data/score_service.dart';
import 'package:circle_fitness/features/habits/domain/habit_provider.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/member_switch_server.dart';
import '../support/quiesce.dart';

Future<void> until(bool Function() done, String what) async {
  final clock = Stopwatch()..start();
  while (!done()) {
    if (clock.elapsed > const Duration(seconds: 10)) fail('never: $what');
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

// M18 · FT-9: was a fixed 60 ms sleep before the "nothing (more) awarded"
// checks; under load a late award could land after them. Now waits until the
// server has seen no new request for a while (quiesce, as MC-2 does).
Future<void> settle(MemberSwitchServer server) =>
    quiesce(() => server.seen.length, what: 'requests');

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

  /// a1: a counted habit (target 4). a2: a plain tick habit.
  void habits({String counted = 'Stretch'}) => server.rows['client_habits'] = {
        memberA: [
          {'id': 'a1', 'name': counted, 'target_value': 4, 'unit': 'times'},
          {'id': 'a2', 'name': 'Walk', 'target_value': 1},
        ],
      };

  Future<LiveHabitNotifier> loaded() async {
    final n = LiveHabitNotifier(CoachProgramService(), ScoreService());
    addTearDown(n.dispose);
    await until(() => n.state is AsyncData, 'the habits');
    return n;
  }

  Iterable<String> actions() => server
      .writes('award_points')
      .map((w) => (w.body as Map)['p_action'] as String);

  test('reaching the target awards what the tick awards', () async {
    habits();
    final n = await loaded();
    expect(await n.updateValue('a1', 4), isTrue);
    await until(() => server.writes('award_points').isNotEmpty, 'the award');
    await settle(server);

    final day = server.writes('daily_scores').single;
    expect((
      day.who,
      day.row['user_id'],
      day.row['habits_points']
    ), (
      memberA,
      memberA,
      10
    ), reason: 'THE defect: the day\'s habits points never moved');
    expect(actions(), ['habit_complete']);
    expect(server.writes('award_points').single.who, memberA);
    expect(n.state.valueOrNull!.first.isCompletedToday, isTrue);
    expect(reported, isEmpty);
  });

  test('control: the tick path awards the same for the same habit', () async {
    habits();
    final n = await loaded();
    expect(await n.toggleComplete('a1'), isTrue);
    await until(() => server.writes('award_points').isNotEmpty, 'the award');
    await settle(server);
    expect(server.writes('daily_scores').single.row['habits_points'], 10);
    expect(actions(), ['habit_complete']);
  });

  test('a water habit reached by value also earns water_goal', () async {
    habits(counted: 'Drink water');
    final n = await loaded();
    expect(await n.updateValue('a1', 4), isTrue);
    await until(() => server.writes('award_points').length == 2, 'the awards');
    expect(actions(), ['habit_complete', 'water_goal']);
  });

  test('the last open habit reached by value earns habits_all', () async {
    habits();
    final n = await loaded();
    expect(await n.toggleComplete('a2'), isTrue);
    await until(() => server.writes('award_points').isNotEmpty, 'a2 award');
    expect(await n.updateValue('a1', 4), isTrue);
    await until(() => server.writes('award_points').length == 3, 'the awards');
    expect(actions(), ['habit_complete', 'habit_complete', 'habits_all']);
    expect(server.writes('daily_scores').last.row['habits_points'], 20);
  });

  test('a value short of the target awards nothing', () async {
    habits();
    final n = await loaded();
    expect(await n.updateValue('a1', 3), isTrue);
    await settle(server);
    expect(server.writes('habit_logs'), isNotEmpty, reason: 'it was saved');
    expect(server.writes('daily_scores'), isEmpty);
    expect(server.writes('award_points'), isEmpty);
  });

  test('past the target again (slider drag): awarded once, not per step',
      () async {
    habits();
    final n = await loaded();
    expect(await n.updateValue('a1', 4), isTrue);
    await until(() => server.writes('award_points').isNotEmpty, 'the award');
    expect(await n.updateValue('a1', 5), isTrue);
    expect(await n.updateValue('a1', 6), isTrue);
    await settle(server);
    expect(server.writes('daily_scores').length, 1);
    expect(actions(), ['habit_complete']);
  });

  test('back below the target recounts the day, as the untick does', () async {
    habits();
    final n = await loaded();
    expect(await n.updateValue('a1', 4), isTrue);
    await until(() => server.writes('award_points').isNotEmpty, 'the award');
    expect(await n.updateValue('a1', 2), isTrue);
    await until(() => server.writes('daily_scores').length == 2, 'the recount');
    expect(server.writes('daily_scores').last.row['habits_points'], 0);
    expect(actions(), ['habit_complete'], reason: 'no award for going back');
    expect(n.state.valueOrNull!.first.isCompletedToday, isFalse);
  });
}
