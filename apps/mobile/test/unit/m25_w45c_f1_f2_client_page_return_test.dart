import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/two_coach_postgrest.dart';

// Mission 25 · W45c · F1 route (b) and F2 (REVIEW_W45b F1, F2): follow-ups on
// W45b's B1, which keeps the coach's client page when a re-read that the
// app's RETURN asked for fails.
//
// F1 (b) · A re-read that a WRITE asked for (Assign Program / Nutrition /
//      Habits, the Copilot) was still out when the app went to the
//      background. Back ≥ 50 minutes later, the return asked for a re-read
//      of its own, and that read was taken for the return's: when it failed,
//      the page kept the PRE-WRITE data and said nothing (the coach had just
//      seen the sheet close as a success; "No nutrition plan assigned yet").
//      On W5 and BASE that read ended in "Could not load this client". It
//      does again: only a page that had settled is kept.
//      (Route (a), the same-rebuild coincidence, is in
//      test/widget/m25_w45c_f1_write_then_return_test.dart: it needs the
//      sheets' own write.)
// F2 · A page the return kept was armed by the FAILED read: no signing time
//      at all when that read failed before its signing (never read again on
//      a return), or that read's own time when it failed after (the kept,
//      expired URLs stayed until 50 more minutes). The next return now reads
//      a kept page again, whatever the age, once per return.
//
// Nothing new is said. Time comes from `localNow()` (`localDayClock`).
// Harness: m25_w45b_b_ps14_resume_followups_test.dart's. MOCKED.
// HOW TO SEE IT FAIL: coach_ecosystem_provider.dart from
// cplus-run/mission25/impl/W45c/before/ (logs/F1F2_before.log).

const _client = 'cl-w45c';
const _profiles = 'GET user_profiles:$memberA';
const _gallerySign = 'POST g1.jpg:$memberA';
const _weights = 'GET weight_logs:$memberA';

/// M26 · W5 · M25-TIA-11: [TwoCoachPostgrest] that also knows which requests
/// are still out, and whether the test holds each one on purpose.
class _Tracked extends TwoCoachPostgrest {
  final _out = <(String, Completer<void>?)>[];

  /// Every request answered, or held by a hold the test has not released.
  bool get idle => _out.every((e) => e.$2 != null && !e.$2!.isCompleted);

  @override
  void reset() {
    super.reset();
    _out.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.startsWith('/auth/v1/')) return super.send(request);
    final answer = super.send(request);
    // TwoCoachPostgrest counts the request and takes its hold before its
    // first await.
    final key = calls.last;
    final entry = (key, holds[key]);
    _out.add(entry);
    try {
      return await answer;
    } finally {
      _out.remove(entry);
    }
  }
}

void main() {
  late _Tracked server;
  late ProviderContainer c;
  final reported = <AppFailure>[];
  var now = DateTime(2026, 12, 10, 9);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Tracked();
    await initTwoMemberSupabase(server);
  });

  Future<void> until(bool Function() ok, String what) async {
    for (var i = 0; i < 400 && !ok(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(ok(), isTrue, reason: 'never: $what');
  }

  /// M26 · W5 · M25-TIA-11: what "nothing more" is asserted after. Was: the
  /// event queue, then a fixed 30 x 5 ms of real time, which a slow re-read
  /// could outlast. Now the old 150 ms is only a floor: it also waits for the
  /// container's scheduled rebuilds and disposals ([ProviderContainer.pump]),
  /// for every request to be answered (or held by the test on purpose), and
  /// for 8 rounds in a row in which no request came. It fails, naming what
  /// never settled.
  Future<void> quiet() async {
    await pumpEventQueue();
    final clock = Stopwatch()..start();
    var still = 0;
    var seen = -1;
    // M27 · B7 · D-21 (W5-5): also at least the 30 event-loop turns of the
    // old fixed wait (30 x 5 ms), however slow the machine.
    var turns = 0;
    while (still < 8 ||
        turns < 30 ||
        clock.elapsed < const Duration(milliseconds: 150)) {
      if (clock.elapsed > const Duration(seconds: 25)) {
        fail('never quiet: idle ${server.idle}, ${server.calls.length} calls');
      }
      await c.pump();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      turns++;
      final now = server.calls.length;
      still = server.idle && now == seen ? still + 1 : 0;
      seen = now;
    }
  }

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    now = DateTime(2026, 12, 10, 9);
    localDayClock = () => now;
    await signInAs(memberA);
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    ]);
    c.listen(currentUserProvider, (_, __) {});
    await until(() => c.read(currentUserProvider)?.id == memberA, 'A');
    await pumpEventQueue();
    server.seed('user_profiles', memberA, [
      {'id': _client, 'first_name': 'Alma'}
    ]);
    server.seed('progress_photo_logs', memberA, [
      {
        'id': 'p1',
        'user_id': _client,
        'storage_path': '$_client/g1.jpg',
        'logged_at': '2026-12-09T08:00:00Z',
      }
    ]);
    server.photos.add('$_client/g1.jpg');
  });

  tearDown(() {
    localDayClock = DateTime.now;
    resetFailureSink();
    c.dispose();
  });

  final page = clientDetailProvider(_client);

  Future<void> open() async {
    c.read(openClientPagesProvider).opened(_client, memberA);
    c.listen(page, (_, __) {});
    await until(() => c.read(page).hasValue, 'the page');
  }

  Future<void> settled() =>
      until(() => !c.read(page).isLoading, 'the page settled');

  void away() {
    final b = TestWidgetsFlutterBinding.instance;
    b.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    b.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    b.handleAppLifecycleStateChanged(AppLifecycleState.paused);
  }

  Future<void> back(Duration after) async {
    now = now.add(after);
    final b = TestWidgetsFlutterBinding.instance;
    b.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    b.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    b.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await quiet();
  }

  Future<void> awayFor(Duration after) async {
    away();
    await back(after);
  }

  /// The write landed: the client now has an active nutrition plan.
  void planAssigned() => server.seed('client_nutrition_plans', memberA, [
        {
          'client_id': _client,
          'is_active': true,
          'calories_target': 2100,
        }
      ]);

  group("F1 (b) · a write's re-read out across the background", () {
    test(
        'after its signing: the return\'s failed re-read ends in the error, '
        'not the pre-write page', () async {
      await open();
      expect(c.read(page).requireValue['nutrition_plan'], isNull,
          reason: 'premise: no plan yet');
      planAssigned();
      final hold = server.holds[_weights] = Completer<void>();
      // What the sheets do once their write is saved (M25 · FIX6 ·
      // M25-FIN-11(a): through the production helper, which marks the read
      // as the write's, not a bare invalidate).
      rereadClientPageAfterWrite(c, _client);
      await until(() => server.count(_weights) == 2,
          "premise: the write's re-read is out, past its signing");
      expect(server.count(_gallerySign), 2, reason: 'premise: signed');
      server.fails.add(_weights);
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_weights) == 3,
          'premise: the return asked for a re-read too');
      hold.complete();
      await settled();
      await quiet();
      expect(c.read(page).hasError, isTrue,
          reason: 'THE defect: the PRE-WRITE page was kept, with no error '
              '("No nutrition plan assigned yet" after the sheet said '
              'saved); W5 and BASE said "Could not load this client"');
      expect(reported.map((f) => f.origin), contains('clientDetailProvider'));
    });

    test(
        'during its signing: the return\'s failed re-read ends in the error, '
        'not the pre-write page', () async {
      await open();
      planAssigned();
      final hold = server.holds[_gallerySign] = Completer<void>();
      rereadClientPageAfterWrite(c, _client); // FIX6 · M25-FIN-11(a)
      await until(() => server.count(_gallerySign) == 2,
          "premise: the write's re-read is signing");
      server.fails.add(_weights);
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_profiles) == 3,
          'premise: the return asked for a re-read too');
      hold.complete();
      await settled();
      await quiet();
      expect(c.read(page).hasError, isTrue,
          reason: 'THE defect: the PRE-WRITE page was kept, with no error');
    });
  });

  group('F2 · a page the return kept', () {
    test(
        'its read failed before the signing: the next return reads it '
        'again, whatever the age', () async {
      await open();
      server.fails.add(_profiles);
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_profiles) == 2, 'premise: read again');
      await settled();
      expect(c.read(page).hasError, isFalse, reason: 'premise: kept (B1)');
      server.fails.remove(_profiles);
      await awayFor(const Duration(minutes: 5));
      await until(
          () => server.count(_profiles) == 3,
          'THE defect: the failed read never signed, so no return read the '
          'kept page again; its URLs expired');
      await settled();
      await until(() => server.count(_gallerySign) == 2, 'signed again');
      expect(c.read(page).hasError, isFalse);
      expect(c.read(page).requireValue['progress_photos'], hasLength(1));
    });

    test(
        'its read failed after the signing: the next return reads it '
        'again, whatever the age', () async {
      await open();
      server.fails.add(_weights);
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_weights) == 2, 'premise: read again');
      await settled();
      expect(c.read(page).hasError, isFalse, reason: 'premise: kept (B1)');
      expect(server.count(_gallerySign), 2,
          reason: 'premise: the failed read signed, after which it failed');
      server.fails.remove(_weights);
      await awayFor(const Duration(minutes: 5));
      await until(
          () => server.count(_gallerySign) == 3,
          "THE defect: aged from the failed read's signing (5 minutes), "
          'not the kept URLs\' (75): not read again');
      await settled();
      expect(c.read(page).hasError, isFalse);
    });

    test('once per return, and not again once it was read', () async {
      await open();
      server.fails.add(_profiles);
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_profiles) == 2, 'premise: read again');
      await settled();
      // Still failing: kept again, read once for this return.
      await awayFor(const Duration(minutes: 5));
      await until(() => server.count(_profiles) == 3, 'read again on return');
      await settled();
      await quiet();
      expect(server.count(_profiles), 3, reason: 'once per return, no loop');
      expect(c.read(page).hasError, isFalse, reason: 'kept again');
      // It answers: read once, and the page is no longer kept.
      server.fails.remove(_profiles);
      await awayFor(const Duration(minutes: 5));
      await until(() => server.count(_profiles) == 4, 'read again on return');
      await settled();
      await quiet();
      expect(server.count(_profiles), 4, reason: 'once per return, no loop');
      await awayFor(const Duration(minutes: 5));
      expect(server.count(_profiles), 4,
          reason: 'read and signed 5 minutes ago: not read again');
      expect(server.count(_gallerySign), 2);
      expect(c.read(page).hasError, isFalse);
    });
  });
}
