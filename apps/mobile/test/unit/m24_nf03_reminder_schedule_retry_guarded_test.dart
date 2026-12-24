// Mission 24 · M23-NF-03 (HB-3) · after a start-up reminder failure, the
// retry inside scheduleHabitReminders was unguarded.
//
// M23 D-06 lets the app start when the notifications plugin refuses to
// initialise, and leaves the service not started so its next use tries
// again. The next use is LiveHabitNotifier._load, which calls
// `HabitReminderService().scheduleHabitReminders(habits)` without awaiting
// it (habit_provider.dart). Its `await initialize()` had no try: a second
// refusal became an uncaught async error, recorded nowhere (lib/ has no
// PlatformDispatcher.onError or runZonedGuarded). It is now caught there,
// recorded once as `HabitReminderService.schedule`, and the run ends with
// nothing scheduled, as cancelAll already does for its own initialize. No new
// retry: each schedule still tries once, as before.
//
// The calls below are made as the provider makes them, not awaited by the
// caller: each runs in a zone that collects what escapes uncaught.
//
// Harness: habit_reminders_leave_with_account_test.dart's (the local
// notifications method channel mocked; the account harness). MOCKED.
// ORDER MATTERS: the service is a singleton, and once `initialize` succeeds
// (the last test) it stays started for the rest of the file.
// HOW TO SEE IT FAIL: the worktree's habit_reminder_service.dart before M24
// (logs/NF-03_before.log).
import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/habits/data/habit_reminder_service.dart';
import 'package:circle_fitness/features/habits/data/models/habit_model.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/account_app.dart';

const _channel = MethodChannel('dexterous.com/flutter/local_notifications');

final _server = AccountServer();
final _realtime = FakeRealtime();
final _failures = <AppFailure>[];
final _calls = <String>[];
final _scheduled = <int, String>{};

/// The plugin refuses to start while true.
var _refuse = true;

/// When set, `initialize` waits for it (a start in flight).
Completer<void>? _initGate;

Habit _habit(String name) => Habit(
      id: name,
      name: name,
      emoji: 'x',
      category: HabitCategory.health,
      targetValue: 1,
      unit: 'times',
      currentStreak: 3,
      longestStreak: 3,
      completedDates: const [],
      isCompletedToday: false,
      currentValue: 0,
      reminderTime: '08:30',
    );

final _threeOfA = [
  for (final n in ['A-one', 'A-two', 'A-three']) _habit(n)
];

void main() {
  final service = HabitReminderService();
  final uncaught = <Object>[];

  /// As habit_provider.dart calls it: not awaited by the caller. What escapes
  /// is collected in [uncaught]; returns when the call has ended.
  Future<void> scheduleUnawaited(List<Habit> habits) {
    final ended = Completer<void>();
    runZonedGuarded(() async {
      try {
        await service.scheduleHabitReminders(habits);
      } finally {
        ended.complete();
      }
    }, (e, _) => uncaught.add(e));
    return ended.future;
  }

  Iterable<AppFailure> recorded() =>
      _failures.where((f) => f.origin == 'HabitReminderService.schedule');

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
      _calls.add(call.method);
      switch (call.method) {
        case 'initialize':
          await _initGate?.future;
          if (_refuse) {
            throw PlatformException(code: 'error', message: 'no plugin');
          }
          return true;
        case 'requestNotificationsPermission':
          return true;
        case 'cancel':
          _scheduled.remove((call.arguments as Map)['id'] as int);
        case 'zonedSchedule':
          final args = call.arguments as Map;
          _scheduled[args['id'] as int] = args['title'] as String;
      }
      return null;
    });
    await initAccountSupabase(_server, _realtime, MemoryStore());
  });

  setUp(() async {
    _server.reset();
    _calls.clear();
    _scheduled.clear();
    _failures.clear();
    uncaught.clear();
    _initGate = null;
    setFailureSink(_failures.add);
    addTearDown(resetFailureSink);
    await signInAs(acctA);
  });

  tearDown(() async {
    _initGate = null;
    await signOut();
  });

  test(
      'the plugin refusing again and again: each schedule tries once, is '
      'recorded once, and nothing escapes', () async {
    _refuse = true;
    for (var i = 0; i < 3; i++) {
      await scheduleUnawaited(_threeOfA);
    }
    expect(uncaught, isEmpty,
        reason: 'THE defect: an uncaught async error, recorded nowhere');
    expect(recorded(), hasLength(3), reason: 'each failure, once');
    expect(
        recorded().map((f) => f.error), everyElement(isA<PlatformException>()));
    expect(_calls.where((c) => c == 'initialize'), hasLength(3),
        reason: 'one attempt per schedule: no retry loop');
    expect(_calls, isNot(contains('zonedSchedule')));
    expect(_scheduled, isEmpty);
  });

  test(
      'A -> B while the retry is in flight, and it fails: nothing of A\'s is '
      'scheduled, it is recorded once, and nothing escapes', () async {
    _refuse = true;
    _initGate = Completer<void>();
    final run = scheduleUnawaited(_threeOfA);
    await Future<void>.delayed(Duration.zero);
    expect(_calls, contains('initialize'), reason: 'premise: in flight');
    await signInAs(acctB);
    _initGate!.complete();
    await run;
    expect(uncaught, isEmpty, reason: 'THE defect');
    expect(recorded(), hasLength(1));
    expect(_calls, isNot(contains('zonedSchedule')));
    expect(_scheduled, isEmpty);
  });

  test('the retry succeeds: A\'s reminders are scheduled, nothing recorded',
      () async {
    _refuse = false;
    await scheduleUnawaited(_threeOfA);
    expect(uncaught, isEmpty);
    expect(_failures, isEmpty);
    expect(_calls, contains('initialize'), reason: 'it was a retry');
    expect(_scheduled.values.map((t) => t.split(' ').last),
        ['A-one!', 'A-two!', 'A-three!']);
  });
}
