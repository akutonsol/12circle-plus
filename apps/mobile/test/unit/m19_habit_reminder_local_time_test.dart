import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/habits/data/habit_reminder_service.dart';
import 'package:circle_fitness/features/habits/data/models/habit_model.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/account_app.dart';

// Mission 19 · CH-6 · a habit reminder at "08:30" is at 08:30 on the member's
// clock.
//
// `_scheduleDaily` built the time as `TZDateTime(tz.local, …, 8, 30)`, but
// nothing in the app sets `tz.local` (there is no device-zone lookup), and
// `initializeTimeZones()` leaves it UTC: a member in New York got "08:30" at
// 08:30 UTC — 03:30 or 04:30 their time. The next 08:30 on the device's clock
// is now taken from `DateTime` (which knows the device's zone) and handed to
// the plugin as that instant.
//
// Latent today: nothing in the app writes `reminder_time` yet (M18 sweep
// CH-6, B-5). Residual, recorded: the plugin repeats it daily at the same
// instant, so after a daylight-saving change it is an hour off until the
// reminders are next scheduled (every time the habit list loads).
//
// This test tells the two apart in any zone that is not UTC (the host's,
// America/Jamaica; the final gates' America/New_York). Under TZ=UTC both
// codes put 08:30 at 08:30 and it passes either way.
//
// MOCKED: the flutter_local_notifications Android channel (the
// habit_reminders_leave_with_account pattern); a signed-in account.
// HOW TO SEE IT FAIL: habit_reminder_service.dart from
// cplus-run/mission19/before_copies/ch6/.

const _channel = MethodChannel('dexterous.com/flutter/local_notifications');

final _server = AccountServer();
final _realtime = FakeRealtime();
final _scheduled = <Map>[];

Habit _habit(String name, String at) => Habit(
      id: name,
      name: name,
      emoji: 'x',
      category: HabitCategory.health,
      targetValue: 1,
      unit: 'times',
      currentStreak: 0,
      longestStreak: 0,
      completedDates: const [],
      isCompletedToday: false,
      currentValue: 0,
      reminderTime: at,
    );

void main() {
  final service = HabitReminderService();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
      switch (call.method) {
        case 'initialize':
        case 'requestNotificationsPermission':
          return true;
        case 'zonedSchedule':
          _scheduled.add(Map.of(call.arguments as Map));
      }
      return null;
    });
    await initAccountSupabase(_server, _realtime, MemoryStore());
    await service.initialize();
  });

  setUp(() async {
    _server.reset();
    _scheduled.clear();
    setFailureSink((_) {});
    addTearDown(resetFailureSink);
    await signInAs(acctA);
  });

  tearDown(signOut);

  /// The instant the plugin was asked for, on this device's clock.
  DateTime at(Map args) =>
      DateTime.parse(args['scheduledDateTimeISO8601'] as String).toLocal();

  test('"08:30" is 08:30 on the device\'s clock, the next one to come',
      () async {
    final before = DateTime.now();
    await service.scheduleHabitReminders([_habit('Walk', '08:30')]);
    expect(_scheduled, hasLength(1), reason: 'premise: scheduled');
    final when = at(_scheduled.single);
    expect([when.hour, when.minute], [8, 30],
        reason: 'THE defect: 08:30 in UTC, not on the member\'s clock '
            '(device offset ${before.timeZoneOffset})');
    expect(when.isAfter(before), isTrue,
        reason: 'the next one, not a past one');
    expect(when.difference(before), lessThanOrEqualTo(const Duration(days: 1)));
    expect(_scheduled.single['matchDateTimeComponents'],
        DateTimeComponents.time.index,
        reason: 'still daily');
  });

  test('a time already gone today is tomorrow\'s, at the same clock time',
      () async {
    // 00:00 has always passed (or is now): the next one is tomorrow.
    final before = DateTime.now();
    await service.scheduleHabitReminders([_habit('Sleep', '00:00')]);
    final when = at(_scheduled.single);
    expect([when.hour, when.minute], [0, 0],
        reason: 'THE defect: midnight UTC, not the member\'s midnight');
    final tomorrow = DateTime(before.year, before.month, before.day + 1);
    expect([when.year, when.month, when.day],
        [tomorrow.year, tomorrow.month, tomorrow.day]);
  });
}
