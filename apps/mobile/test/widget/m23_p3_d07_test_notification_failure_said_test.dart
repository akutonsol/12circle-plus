// Mission 23 · P3 · D-07 (category-1 part): a test notification that could
// not be sent is said so.
//
// The Habits header's "Test" button awaited `sendTestNow()` with no try and
// then always said "Test notification sent.": when the plugin threw, the
// throw escaped the tap handler and nothing was said at all. Now the failure
// is recorded (`HabitScreen.testNotification`) and the member is told
// `couldntMessage('send a test notification', e)` — the app's established
// failure sentence. The success text and the button are unchanged.
//
// Not changed here (owner decisions, D-07 part 2): wording for "notifications
// are off" (a denied permission does not throw), the button itself
// (OD-M17-20), and iOS foreground presentation (device).
//
// Harness: a signed-in member over the row-checking PostgREST with one habit;
// the local-notifications channel mocked, throwing on `show` when told to.
// MOCKED.
// HOW TO SEE IT FAIL: habit_screen.dart from the worktree before M23
// (logs/d07_before.log): the PlatformException escapes the tap handler and no
// message appears.
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/habits/presentation/habit_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/row_checking_postgrest.dart';

const _uid = '00000000-0000-4000-8000-0000000d0007';
const _channel = MethodChannel('dexterous.com/flutter/local_notifications');

void main() {
  late RowCheckingPostgrest server;
  final failures = <AppFailure>[];
  final shown = <int>[];
  var refuseShow = false;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
      switch (call.method) {
        case 'initialize':
        case 'requestNotificationsPermission':
          return true;
        case 'show':
          if (refuseShow) {
            throw PlatformException(code: 'error', message: 'refused');
          }
          shown.add((call.arguments as Map)['id'] as int);
      }
      return null;
    });
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    server.reset();
    server.reads['client_habits'] = [
      {
        'id': 'h1',
        'client_id': _uid,
        'name': 'Stretch',
        'target_value': 1,
        'unit': 'times',
        'category': 'health',
        'emoji': '🧘',
      },
    ];
    server.reads['habit_logs'] = <Object>[];
    shown.clear();
    failures.clear();
    setFailureSink(failures.add);
    addTearDown(resetFailureSink);
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: HabitScreen())));
    await settle(t);
    expect(find.text('Stretch'), findsOneWidget, reason: 'premise: loaded');
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  testWidgets('the plugin refusing: "Couldn\'t send a test notification"',
      (t) async {
    await open(t);
    refuseShow = true;
    await t.tap(find.text('Test'));
    await settle(t);

    final said = couldntMessage('send a test notification',
        PlatformException(code: 'error', message: 'refused'));
    expect(find.text(said), findsOneWidget,
        reason: 'THE defect: the throw escaped and nothing was said');
    expect(find.text('Test notification sent.'), findsNothing,
        reason: 'not claimed sent');
    expect(shown, isEmpty);
    expect(failures.map((f) => f.origin), ['HabitScreen.testNotification']);
    expect(failures.single.error, isA<PlatformException>());
    await close(t);
  });

  testWidgets('control: sent, the success text is unchanged', (t) async {
    await open(t);
    refuseShow = false;
    await t.tap(find.text('Test'));
    await settle(t);
    expect(shown, [9999]);
    expect(find.text('Test notification sent.'), findsOneWidget);
    expect(find.textContaining("Couldn't"), findsNothing);
    expect(failures, isEmpty);
    await close(t);
  });
}
