import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/womens_health/presentation/womens_health_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · S3 · REVIEW_S2 F1: Women's Health's cycle sheets run their
// write through `_runSheetWrite`, which, after the await, told the sheet
// (`onMessage`, the StatefulBuilder's setState) and bumped the screen's
// refresh (`ref.read`) with no mounted check. A write that landed after the
// member swiped the sheet away, or after an account change (AccountScope
// unmounts the whole generation), touched a disposed sheet ("setState()
// called after dispose()") or a disposed screen's ref ("Cannot use ref after
// the widget was disposed"): an unhandled error, and the result never said.
//
// The fix: the sheet's words only while the sheet is mounted, and the
// screen's refresh only while the SCREEN is mounted, so a sheet swiped away
// after a successful log still refreshes the screen. No wording changed.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B;
// every request logged with the account its bearer token names; any request
// held) behind the REAL CycleService, under the REAL AccountScope. A held
// request is seen in the log once frames have run (settleReal).
// HOW TO SEE IT FAIL: womens_health_screen.dart from cplus-run/mission25/
// impl/S3/before/ (logs/F1_before.log).
// M26 · W5 · M25-FIN-08(a): the tests that end in "nothing happened" (no
// exception, nothing said, nothing read again) assert it once the released
// write HAS been answered and nothing more comes ([_settleAfter]), not after
// a fixed budget. No expected value changed.

bool _logPeriod(Sent s) => s.table == 'cycle_logs' && s.method == 'POST';
bool _openRead(Sent s) =>
    s.table == 'cycle_logs' &&
    s.method == 'GET' &&
    s.query.contains('end_date');
bool _statusRead(Sent s) => s.table == 'cycle_settings' && s.method == 'GET';

/// M26 · W5 · M25-FIN-08(a): [CoachToolsServer] that also knows which
/// requests are still out (and whether the test holds each on purpose) and
/// which have been answered, that is, handed back to the client.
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
    // CoachToolsServer logs the request and takes its hold (the first match)
    // before its first await.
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

/// M26 · W5 · M25-FIN-08(a): what "nothing is read again" is asserted after,
/// once the held write is released. Was: [settleReal] (5 rounds of 5 ms of
/// real time and an 80 ms frame), a budget that could end before the write's
/// own answer had come back. Now: the same rounds, as many as it takes, until
/// the write [match] names HAS been answered, nothing is out (or only what the
/// test still holds), and five rounds in a row brought no new request. Never
/// fewer rounds than [settleReal]; it fails, naming what never came.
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

  /// The request has gone out, as A, and is held.
  Future<void> sent(WidgetTester t, bool Function(Sent) match) async {
    await settleReal(t);
    expect(server.log.where(match).map((s) => s.who), [memberA],
        reason: 'premise: sent as A, and held');
  }

  /// The member swipes the sheet away (a tap on the barrier above it).
  Future<void> closeSheet(WidgetTester t) async {
    await t.tapAt(const Offset(600, 20));
    await settleReal(t);
    expect(find.text('Log your period'), findsNothing,
        reason: 'premise: the sheet is gone');
    expect(find.byType(WomensHealthScreen), findsOneWidget,
        reason: 'premise: the screen is still there');
  }

  testWidgets(
      'control: the sheet open, the save fails: the sheet says so and stays',
      (t) async {
    await openSheet(t);
    server.failing = _logPeriod;
    await t.tap(find.text('Save'));
    await settleReal(t);
    expect(t.takeException(), isNull);
    expect(find.text(cycleSaveFailedMessage), findsOneWidget);
    expect(reported.map((f) => f.origin), ['WomensHealthScreen.logPeriod']);
    await unmountAll(t);
  });

  testWidgets(
      'control: the sheet open, the save lands: the screen refreshes and the '
      'sheet closes', (t) async {
    await openSheet(t);
    final reads = server.log.where(_statusRead).length;
    await t.tap(find.text('Save'));
    await settleReal(t);
    expect(t.takeException(), isNull);
    expect(server.log.where(_logPeriod).map((s) => s.who), [memberA]);
    expect(server.log.where(_statusRead).length, greaterThan(reads),
        reason: 'the screen reads the cycle again');
    expect(find.text('Log your period'), findsNothing);
    expect(reported, isEmpty);
    await unmountAll(t);
  });

  testWidgets(
      'the sheet is swiped away while the save is out, then it FAILS: nothing '
      'throws; recorded once', (t) async {
    await openSheet(t);
    server.failing = _logPeriod;
    final hold = server.hold(_logPeriod);
    await t.tap(find.text('Save'));
    await sent(t, _logPeriod);
    await closeSheet(t);
    hold.complete();
    await _settleAfter(t, server, _logPeriod); // M26 · W5 · M25-FIN-08(a)
    expect(t.takeException(), isNull,
        reason: 'F1: the failure words were set on the disposed sheet');
    expect(reported.map((f) => f.origin), ['WomensHealthScreen.logPeriod']);
    expect(find.text(cycleSaveFailedMessage), findsNothing);
    await unmountAll(t);
  });

  testWidgets(
      'the sheet is swiped away while "Period ended" reads, and there is no '
      'period in progress: nothing throws', (t) async {
    await openSheet(t);
    final hold = server.hold(_openRead);
    await t.tap(find.text('Period ended'));
    await sent(t, _openRead);
    await closeSheet(t);
    hold.complete();
    await _settleAfter(t, server, _openRead); // M26 · W5 · M25-FIN-08(a)
    expect(t.takeException(), isNull,
        reason: 'F1: the refusal was set on the disposed sheet');
    expect(reported, isEmpty);
    expect(find.text(noOpenPeriodMessage), findsNothing);
    await unmountAll(t);
  });

  testWidgets(
      'the sheet is swiped away while the save is out, then it LANDS: the '
      'screen still refreshes', (t) async {
    await openSheet(t);
    final hold = server.hold(_logPeriod);
    await t.tap(find.text('Save'));
    await sent(t, _logPeriod);
    await closeSheet(t);
    final reads = server.log.where(_statusRead).length;
    hold.complete();
    await settleReal(t);
    expect(t.takeException(), isNull);
    expect(server.log.where(_statusRead).length, greaterThan(reads),
        reason: 'a closed sheet must not stop the screen showing the log');
    expect(reported, isEmpty);
    await unmountAll(t);
  });

  for (final (name, fails) in [('lands', false), ('fails', true)]) {
    testWidgets(
        'A -> B while the save is out, then it $name: nothing throws, '
        'nothing is said to B', (t) async {
      await openSheet(t);
      if (fails) server.failing = _logPeriod;
      final hold = server.hold(_logPeriod);
      await t.tap(find.text('Save'));
      await sent(t, _logPeriod);
      await switchTo(t, memberB);
      expect(find.text('Log your period'), findsNothing,
          reason: "premise: A's generation (and its sheet) is gone");
      final reads = server.log.where(_statusRead).length;
      hold.complete();
      // M26 · W5 · M25-FIN-08(a): until A's write HAS been answered and
      // nothing more comes, not a fixed budget (see [_settleAfter]).
      await _settleAfter(t, server, _logPeriod);
      expect(t.takeException(), isNull,
          reason: fails
              ? 'F1: the failure words were set on the disposed sheet'
              : "F1: the refresh used the disposed screen's ref");
      expect(server.log.where(_logPeriod).map((s) => s.who), [memberA]);
      expect(reported.map((f) => f.origin),
          fails ? ['WomensHealthScreen.logPeriod'] : isEmpty);
      expect(find.text(cycleSaveFailedMessage), findsNothing);
      // M25 · W6 · REVIEW_S3 R3: an exact count. `everyElement(memberB)` held
      // for an empty list, and every request after the switch carries B's
      // token whoever sends it: it could not tell A's refresh from B's own.
      expect(server.log.where(_statusRead).length, reads,
          reason: "nothing is read again after A's write: not A's refresh, "
              "and B's screen is not refreshed with A's outcome");
      await unmountAll(t);
    });
  }
}
