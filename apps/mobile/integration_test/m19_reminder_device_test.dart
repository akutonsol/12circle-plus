// Mission 19 device run · D3 (CH-6): a habit reminder set for HH:MM is for
// HH:MM on the device's clock, not HH:MM UTC.
//
// qa35's zone is America/Jamaica (UTC−5, no daylight saving), so local and UTC
// differ by five hours. The reminder is set about three minutes ahead through
// the real HabitReminderService and the real flutter_local_notifications
// plugin. The driver saves AlarmManager's record of it (`dumpsys alarm`), and
// the test waits for the notification itself and says when it arrived.
// The service schedules inexact alarms (AndroidScheduleMode.inexact): Android
// may deliver one up to its minimum window (10 minutes on recent versions)
// after the time asked for; that delay is Android's, not the clock error
// CH-6 fixed (which would be five hours).
//
// Nothing in the app sets a reminder time yet (OD-M18-49), so the service is
// called as test/unit/m19_habit_reminder_local_time_test.dart does. No
// backend: a signed-in fake account on an unroutable address
// (test/support/account_app.dart). The reminders are cancelled at the end.
// Driven by cplus-run/mission19/device/drive.sh.

import 'package:circle_fitness/features/habits/data/habit_reminder_service.dart';
import 'package:circle_fitness/features/habits/data/models/habit_model.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/account_app.dart';
import 'm19_device_support.dart';

String _two(int n) => n.toString().padLeft(2, '0');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('D3: a reminder for HH:MM arrives at HH:MM on the device clock',
      (t) async {
    await initAccountSupabase(AccountServer(), FakeRealtime(), MemoryStore());
    await signInAs(acctA);
    final service = HabitReminderService();
    await service.initialize();
    final android = FlutterLocalNotificationsPlugin()
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()!;
    mark('STATE d3 notifications-enabled='
        '${await android.areNotificationsEnabled()}');

    try {
      final now = DateTime.now();
      final at = DateTime(now.year, now.month, now.day, now.hour, now.minute)
          .add(const Duration(minutes: 3));
      final hhmm = '${_two(at.hour)}:${_two(at.minute)}';
      mark('STATE d3 now=$now zone=${now.timeZoneName} '
          'offset=${now.timeZoneOffset} reminder="$hhmm" local=$at '
          'utc=${at.toUtc()} (the old defect would have asked for '
          '$hhmm UTC = ${DateTime.utc(at.year, at.month, at.day, at.hour, at.minute).toLocal()} local)');
      await service.scheduleHabitReminders([
        Habit(
          id: 'm19-d3',
          name: 'M19 device check',
          emoji: '✓',
          category: HabitCategory.health,
          targetValue: 1,
          unit: 'times',
          currentStreak: 0,
          longestStreak: 0,
          completedDates: const [],
          isCompletedToday: false,
          currentValue: 0,
          reminderTime: hhmm,
        ),
      ]);
      final pending =
          await FlutterLocalNotificationsPlugin().pendingNotificationRequests();
      mark(
          'STATE d3 pending=${pending.map((p) => '${p.id}:${p.title}').toList()}');
      mark('DO alarm-dump d3_alarm_after_schedule');
      await realWait(const Duration(seconds: 8));

      // Wait for it: the time asked for, plus Android's inexact window.
      final deadline = at.add(const Duration(minutes: 12));
      ActiveNotification? got;
      while (DateTime.now().isBefore(deadline)) {
        final active = await android.getActiveNotifications();
        final mine = active.where((n) => n.id == 1000);
        if (mine.isNotEmpty) {
          got = mine.first;
          break;
        }
        await realWait(const Duration(seconds: 2));
      }
      final arrived = DateTime.now();
      if (got == null) {
        mark('STATE d3 RESULT no notification by $deadline');
      } else {
        final late = arrived.difference(at);
        mark('STATE d3 RESULT arrived=$arrived asked=$at '
            'after=${late.inSeconds}s title="${got.title}" '
            'local-clock-match=${late.inMinutes.abs() < 15}');
        mark('DO notif-shade d3_notification');
        await realWait(const Duration(seconds: 12));
      }
    } finally {
      await service.cancelAll();
      await realWait(const Duration(seconds: 3));
      final left =
          await FlutterLocalNotificationsPlugin().pendingNotificationRequests();
      mark('STATE d3 cleanup pending-after-cancel=${left.length}');
      mark('DO alarm-dump d3_alarm_after_cancel');
      await realWait(const Duration(seconds: 8));
    }
  }, timeout: const Timeout(Duration(minutes: 25)));
}
