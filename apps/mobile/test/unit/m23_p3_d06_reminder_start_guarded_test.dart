// Mission 23 · P3 · D-06 (category-1 part): a failure starting the habit
// reminders must not stop the app starting.
//
// main() ran `await HabitReminderService().initialize();` just before
// `runApp`, with no try: the plugin's initialize (and, on Android 13+, its
// permission request) throwing a PlatformException ended main() there, and the
// app never started. Now main() calls `startHabitReminders()`, which records
// the failure (`main.reminders.initialize`) and returns; the service stays
// uninitialised, so the next schedule or test notification tries again.
//
// Not changed here (owner decision, G-11/D-06 part 2): WHEN the permission is
// asked for.
//
// Harness: the local-notifications method channel, mocked to throw on
// `initialize` (as habit_reminders_leave_with_account_test.dart mocks it).
// MOCKED.
// HOW TO SEE IT FAIL: lib/main.dart from the worktree before M23 (no
// startHabitReminders; logs/d06_before.log), or the helper without its try
// (logs/d06_before_unguarded_helper.log).
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/main.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel('dexterous.com/flutter/local_notifications');

void main() {
  final calls = <String>[];
  final failures = <AppFailure>[];
  var refuse = true;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
      calls.add(call.method);
      if (call.method == 'initialize') {
        if (refuse) {
          throw PlatformException(code: 'error', message: 'no plugin');
        }
        return true;
      }
      if (call.method == 'requestNotificationsPermission') return true;
      return null;
    });
  });

  setUp(() {
    calls.clear();
    failures.clear();
    setFailureSink(failures.add);
    addTearDown(resetFailureSink);
  });

  test('the plugin refusing to start: start-up carries on, and it is recorded',
      () async {
    refuse = true;
    await expectLater(startHabitReminders(), completes,
        reason: 'THE defect: the throw ended main() before runApp');
    expect(calls, contains('initialize'), reason: 'premise: it was asked');
    expect(failures.map((f) => f.origin), ['main.reminders.initialize']);
    expect(failures.single.error, isA<PlatformException>());

    // Not marked started: the next use tries again.
    refuse = false;
    calls.clear();
    await startHabitReminders();
    expect(calls, contains('initialize'));
    expect(failures, hasLength(1), reason: 'the retry succeeded');
  });

  test('main() starts the reminders through the guarded helper, before runApp',
      () {
    final src = File('lib/main.dart').readAsStringSync();
    final body = src.substring(
        src.indexOf('void main() async {'), src.indexOf('runApp('));
    expect(body, contains('await startHabitReminders();'),
        reason: 'THE defect: main() awaited initialize() unguarded');
    expect(body, isNot(contains('HabitReminderService().initialize()')));
  });
}
