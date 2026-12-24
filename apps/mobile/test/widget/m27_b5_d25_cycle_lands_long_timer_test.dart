import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/womens_health/presentation/womens_health_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · B5 · D-25 (M26 FOLLOW2, item 6: a test limit). Women's
// Health's cycle sheet: A's period log is out, B signs in (A -> B), then A's
// write is answered. m25_s3_f1_cycle_sheet_write_lands_after_close_test.dart
// ("A -> B while the save is out, then it lands") asserts "nothing is read
// again" once the write has been answered and nothing more comes
// (`_settleAfter`, M26 · W5 · M25-FIN-08(a)). It moves the fake clock 80 ms a
// round, so a wrong refresh (the screen's cycle read again for whoever is
// signed in, that is B) held on a 2 s timer comes only after the
// assertions, and that test passes (FOLLOW2
// logs/fin08_wrong_after_2s_timer_CURRENT.log).
//
// This file asks the same question and then moves the fake clock past every
// timer up to ten minutes, letting the real event loop turn between steps,
// before asserting the same exact count. The M25 test is not changed (it is
// older than M26); this adds the check.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B;
// every request logged with the account its bearer token names; any request
// held) behind the REAL CycleService, under the REAL AccountScope.
// HOW TO SEE IT FAIL: the mutant `d25_wrong_refresh_after_2s` (B5
// logs/mut_d25_wrong_refresh_after_2s.log): womens_health_screen.dart's
// `_runSheetWrite` waits 2 s and refreshes the signed-in account.

bool _logPeriod(Sent s) => s.table == 'cycle_logs' && s.method == 'POST';
bool _statusRead(Sent s) => s.table == 'cycle_settings' && s.method == 'GET';

/// [CoachToolsServer] that also knows which requests are still out (and
/// whether the test holds each on purpose) and which have been answered.
/// (As in m25_s3_f1_cycle_sheet_write_lands_after_close_test.dart.)
class _Tracked extends CoachToolsServer {
  final _out = <(Sent, Completer<void>?)>[];
  final answered = <Sent>[];

  /// Every request answered, or held by a hold the test has not released.
  bool get idle => _out.every((e) => e.$2 != null && !e.$2!.isCompleted);

  @override
  void reset() {
    super.reset();
    _out.clear();
    answered.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.startsWith('/auth/v1/')) return super.send(request);
    final at = log.length;
    final answer = super.send(request);
    final sent = log[at];
    Completer<void>? hold;
    for (final (match, c) in held) {
      if (match(sent)) {
        hold = c;
        break;
      }
    }
    final entry = (sent, hold);
    _out.add(entry);
    try {
      return await answer;
    } finally {
      _out.remove(entry);
      answered.add(sent);
    }
  }
}

/// Until the write [match] names HAS been answered, nothing is out (or only
/// what the test still holds), and five rounds in a row brought no new
/// request (as the M25 test's `_settleAfter`).
Future<void> _settleAfter(
    WidgetTester t, _Tracked server, bool Function(Sent) match) async {
  final clock = Stopwatch()..start();
  var still = 0;
  var seen = -1;
  while (still < 5) {
    if (clock.elapsed > const Duration(seconds: 30)) {
      fail('Not settled after 30 s: the write answered: '
          '${server.answered.any(match)}; idle: ${server.idle}.');
    }
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await t.pump(const Duration(milliseconds: 80));
    final now = server.log.length;
    still = server.answered.any(match) && server.idle && now == seen
        ? still + 1
        : 0;
    seen = now;
  }
}

/// D-25: the fake clock moved past every timer up to ten minutes (1 s steps,
/// then 10 s, then 1 min), the real event loop turning between steps, so
/// what a timer started fires and its requests are answered; then settled
/// again.
Future<void> _passEveryTimer(
    WidgetTester t, _Tracked server, bool Function(Sent) match) async {
  for (final (step, n) in const [
    (Duration(seconds: 1), 10),
    (Duration(seconds: 10), 5),
    (Duration(minutes: 1), 9),
  ]) {
    for (var i = 0; i < n; i++) {
      await t.pump(step);
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
    }
  }
  await _settleAfter(t, server, match);
}

void main() {
  final server = _Tracked();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    server.tables['cycle_logs'] = [];
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// The screen for A under the real AccountScope, the period sheet open.
  Future<void> openSheet(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 3000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(
        const AccountScope(child: MaterialApp(home: WomensHealthScreen())));
    await settleReal(t);
    await t.tap(find.text('Log period'));
    await settleReal(t);
    expect(find.text('Log your period'), findsOneWidget, reason: 'premise');
  }

  for (final (name, fails) in [('lands', false), ('fails', true)]) {
    testWidgets(
        'A -> B while the save is out, then it $name: nothing is read again, '
        'also once every timer up to ten minutes has run', (t) async {
      await openSheet(t);
      if (fails) server.failing = _logPeriod;
      final hold = server.hold(_logPeriod);
      await t.tap(find.text('Save'));
      await settleReal(t);
      expect(server.log.where(_logPeriod).map((s) => s.who), [memberA],
          reason: 'premise: sent as A, and held');
      await switchTo(t, memberB);
      expect(find.text('Log your period'), findsNothing,
          reason: "premise: A's generation (and its sheet) is gone");
      expect(find.byType(WomensHealthScreen), findsOneWidget,
          reason: "premise: B's screen is up");
      final reads = server.log.where(_statusRead).length;
      final bReads = server.log.where(_statusRead).map((s) => s.who).toList();
      hold.complete();
      await _settleAfter(t, server, _logPeriod);
      expect(server.log.where(_statusRead).length, reads,
          reason: 'as the M25 test asserts');

      await _passEveryTimer(t, server, _logPeriod);
      expect(t.takeException(), isNull);
      expect(server.log.where(_logPeriod).map((s) => s.who), [memberA]);
      expect(reported.map((f) => f.origin),
          fails ? ['WomensHealthScreen.logPeriod'] : isEmpty);
      expect(find.text(cycleSaveFailedMessage), findsNothing);
      expect(server.log.where(_statusRead).map((s) => s.who).toList(), bReads,
          reason: "D-25: nothing is read again after A's write, however "
              'late: not as B (whose token every request now carries)');
      await unmountAll(t);
    });
  }

  testWidgets(
      'control: the sheet open, the save lands: the screen reads the cycle '
      'again (so the count above can move)', (t) async {
    await openSheet(t);
    final reads = server.log.where(_statusRead).length;
    await t.tap(find.text('Save'));
    await _settleAfter(t, server, _logPeriod);
    expect(server.log.where(_statusRead).length, greaterThan(reads));
    expect(server.log.where(_statusRead).last.who, memberA);
    await unmountAll(t);
  });
}
