// Mission 24 · REVIEW_M M-1 · placing a habit reminder was unguarded on the
// same un-awaited path as M23-NF-03.
//
// LiveHabitNotifier._load calls `HabitReminderService().scheduleHabitReminders`
// without awaiting it (habit_provider.dart). NF-03 guarded its `initialize`;
// the loop that places each reminder (`_scheduleDaily` -> the plugin's
// `zonedSchedule`) was still bare. A plugin that refused reminder i (a
// platform refusal, a plugin bug) made an uncaught async error, recorded
// nowhere (lib/ has no PlatformDispatcher.onError or runZonedGuarded), and
// the reminders after i were never placed.
//
// Now the file's own rule for `_clear` applies to placing too: one that
// cannot be placed does not keep the rest; the first failure is recorded,
// once, as `HabitReminderService.schedule`. No retry, nothing else changes:
// the account checks after each placement are as before.
//
// The calls are made as the provider makes them, not awaited by the caller:
// each runs in a zone that collects what escapes uncaught.
//
// Harness: m24_nf03_reminder_schedule_retry_guarded_test.dart's (the local
// notifications method channel mocked; the account harness). MOCKED.
// HOW TO SEE IT FAIL: habit_reminder_service.dart before M24 W
// (cplus-run/mission24/impl/W/before/, logs/M-1_before.log).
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

/// The reminder ids the plugin refuses to place.
final _refuseIds = <int>{};

/// When set, placing id [_gatedId] waits for it.
Completer<void>? _placeGate;
int? _gatedId;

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

  Iterable<int> placeAttempts() => _calls
      .where((c) => c.startsWith('zonedSchedule:'))
      .map((c) => int.parse(c.split(':').last));

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
      switch (call.method) {
        case 'initialize':
          _calls.add(call.method);
          return true;
        case 'requestNotificationsPermission':
          _calls.add(call.method);
          return true;
        case 'cancel':
          _calls.add(call.method);
          _scheduled.remove((call.arguments as Map)['id'] as int);
        case 'zonedSchedule':
          final args = call.arguments as Map;
          final id = args['id'] as int;
          _calls.add('zonedSchedule:$id');
          if (id == _gatedId) await _placeGate?.future;
          if (_refuseIds.contains(id)) {
            throw PlatformException(code: 'error', message: 'refused $id');
          }
          _scheduled[id] = args['title'] as String;
        default:
          _calls.add(call.method);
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
    _refuseIds.clear();
    _placeGate = null;
    _gatedId = null;
    uncaught.clear();
    setFailureSink(_failures.add);
    addTearDown(resetFailureSink);
    await signInAs(acctA);
  });

  tearDown(() async {
    _placeGate = null;
    _gatedId = null;
    await signOut();
  });

  test(
      'the plugin refuses the 2nd of three: nothing escapes, recorded once, '
      'the 1st and 3rd are placed', () async {
    _refuseIds.add(1001);
    await scheduleUnawaited(_threeOfA);
    expect(uncaught, isEmpty,
        reason: 'THE defect: an uncaught async error, recorded nowhere');
    expect(recorded(), hasLength(1));
    expect(recorded().single.error, isA<PlatformException>());
    expect(placeAttempts(), [1000, 1001, 1002], reason: 'each tried once');
    expect(_scheduled.keys, unorderedEquals([1000, 1002]),
        reason: 'one that cannot be placed does not keep the rest');
    expect(_scheduled.values.map((t) => t.split(' ').last),
        unorderedEquals(['A-one!', 'A-three!']));
  });

  test('the 2nd and 3rd refused: the first failure is recorded, once',
      () async {
    _refuseIds.addAll([1001, 1002]);
    await scheduleUnawaited(_threeOfA);
    expect(uncaught, isEmpty, reason: 'THE defect');
    expect(recorded(), hasLength(1), reason: 'the first failure, once');
    expect('${recorded().single.error}', contains('refused 1001'));
    expect(placeAttempts(), [1000, 1001, 1002]);
    expect(_scheduled.keys, [1000]);
  });

  test(
      'A -> B while the 2nd is being placed, and it is refused: nothing '
      'escapes, and none of A\'s is left placed', () async {
    _refuseIds.add(1001);
    _gatedId = 1001;
    _placeGate = Completer<void>();
    final run = scheduleUnawaited(_threeOfA);
    while (!placeAttempts().contains(1001)) {
      await Future<void>.delayed(Duration.zero);
    }
    await signInAs(acctB);
    _placeGate!.complete();
    await run;
    expect(uncaught, isEmpty, reason: 'THE defect');
    expect(recorded(), hasLength(1));
    expect(placeAttempts(), [1000, 1001],
        reason: 'the account left: no further reminder of A\'s is placed');
    expect(_scheduled, isEmpty,
        reason: 'A\'s reminders are taken off when A has left, as before');
  });

  test('control: none refused, all three placed, nothing recorded', () async {
    await scheduleUnawaited(_threeOfA);
    expect(uncaught, isEmpty);
    expect(_failures, isEmpty);
    expect(_scheduled.values.map((t) => t.split(' ').last),
        ['A-one!', 'A-two!', 'A-three!']);
  });
}
