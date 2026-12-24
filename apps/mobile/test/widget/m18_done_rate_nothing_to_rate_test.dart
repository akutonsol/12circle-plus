import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/account_app.dart';

// Mission 18 · CL-3 (completeness sweep): the Train hub's DONE RATE read "0%"
// for a member with nothing to rate.
//
// DONE RATE is completed / (completed + abandoned) sessions over 30 days
// (WorkoutService.getCompletionRate). With no ended session it returned 0,
// drawn "0%": to a new member, "you quit everything". The coach's view of the
// same figure already draws no sessions as "—" (M17 WK-6,
// coach_client_workout_screen.dart). The rate is now null when there is
// nothing to rate, drawn "—"; a real 0% (every ended session abandoned) is
// still "0%".
//
// Harness: the real app root, router and Train hub on the fake server
// (support/account_app.dart). MOCKED.
// HOW TO SEE IT FAIL: workout_service.dart, workout_provider.dart and
// train_hub_screen.dart from cplus-run/mission18/before_copies/cl3/
// (failfirst/m18_cl3_prefix.log).

final _server = AccountServer();
final _realtime = FakeRealtime();

/// The text drawn in the DONE RATE tile.
String _doneRate(WidgetTester t) {
  final tile = find.ancestor(
      of: find.text('DONE RATE'),
      matching: find
          .byWidgetPredicate((w) => w.runtimeType.toString() == '_StatCard'));
  expect(tile, findsOneWidget, reason: 'premise: one DONE RATE tile');
  final texts = t
      .widgetList<Text>(find.descendant(of: tile, matching: find.byType(Text)))
      .map((w) => w.data)
      .where((d) => d != 'DONE RATE')
      .toList();
  expect(texts, hasLength(1), reason: 'premise: the tile draws one figure');
  return texts.single!;
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) => Completer<Object?>().future);
    await initAccountSupabase(_server, _realtime, MemoryStore());
  });

  setUp(() {
    _server.reset();
    setFailureSink((_) {});
    addTearDown(resetFailureSink);
    _server.rows['user_profiles:$acctA'] = [
      {
        'id': acctA,
        'role': 'client',
        'onboarding_complete': true,
        'first_name': 'Alba',
        'last_name': 'L',
        'coaching_mode': 'self_guided',
        'created_at': '2026-01-02T10:00:00Z',
      }
    ];
  });

  Map<String, Object?> session(String status) =>
      {'user_id': acctA, 'status': status};

  testWidgets('no ended session in 30 days: DONE RATE is "—", not "0%"',
      (t) async {
    await mountApp(t, as: acctA, at: '/train');
    await settleApp(t, 20);
    expect(_doneRate(t), '—',
        reason: 'nothing to rate was drawn "0%": "you quit everything"');
    await unmountApp(t, _server);
  });

  testWidgets('control: every ended session abandoned is still "0%"',
      (t) async {
    _server.rows['workout_sessions'] = [session('abandoned')];
    await mountApp(t, as: acctA, at: '/train');
    await settleApp(t, 20);
    expect(_doneRate(t), '0%');
    await unmountApp(t, _server);
  });

  testWidgets('control: one of two ended sessions completed is "50%"',
      (t) async {
    _server.rows['workout_sessions'] = [
      session('completed'),
      session('abandoned'),
    ];
    await mountApp(t, as: acctA, at: '/train');
    await settleApp(t, 20);
    expect(_doneRate(t), '50%');
    await unmountApp(t, _server);
  });
}
