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

// Mission 25 · TIDY2 (REVIEW_W45c N1, N2): two follow-ups on the coach's
// client page, kept when a re-read the app's RETURN asked for fails (W45b B1,
// W45c F1/F2).
//
// N1 · A return's own re-read was still out when the app went to the
//      background again. Back ≥ 50 minutes after that read's signing, the
//      second return asked for a re-read, but `settled()` was false, so that
//      read was not taken for a return's: when it failed, the page showed
//      "Could not load this client", although no write had changed anything.
//      Now a return's build passes its own `onReturn` on: the listener that
//      fires is always the current build's (riverpod 2.6.1 `invalidateSelf`
//      runs `runOnDispose` synchronously, element.dart:292-296), so a read
//      that is out and is a return's is never a write's.
// N2 · A superseded build still runs to its end (riverpod drops its result).
//      A return's read that a write superseded, failing after the write's
//      read had started, marked the page "kept" (W45c F2) after that read had
//      cleared the mark: the next return of any length read it again. Only
//      the current build marks it now.
//
// CONTROL: a write's re-read out across two returns still ends in the error
// (W45c F1 route (b) stays closed).
//
// Nothing new is said. Time comes from `localNow()` (`localDayClock`).
// Harness: m25_w45c_f1_f2_client_page_return_test.dart's. MOCKED.
// HOW TO SEE IT FAIL: coach_ecosystem_provider.dart from
// cplus-run/mission25/impl/TIDY2/before/ (logs/W45cN1N2_before.log).

const _client = 'cl-tidy2';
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

  group("N1 · a second return while a return's re-read is out", () {
    test(
        "after that read's signing: the second return's failed re-read keeps "
        'the page (no write changed it)', () async {
      await open();
      final hold = server.holds[_weights] = Completer<void>();
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_weights) == 2,
          "premise: the return's re-read is out, past its signing");
      expect(server.count(_gallerySign), 2, reason: 'premise: signed');
      server.fails.add(_weights);
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_weights) == 3,
          'premise: the second return asked for a re-read');
      hold.complete();
      await settled();
      await quiet();
      expect(reported.map((f) => f.origin), contains('clientDetailProvider'),
          reason: 'premise: the re-read failed, and it is recorded');
      expect(c.read(page).hasError, isFalse,
          reason: 'THE defect (REVIEW_W45c N1): the read was not taken for '
              "a return's, because the first return's was still out, and "
              'the page said "Could not load this client" over data no '
              'write had changed');
      expect(c.read(page).requireValue['progress_photos'], hasLength(1));
      expect(server.count(_profiles), 3, reason: 'no loop');
    });

    test(
        "during that read's signing: the second return's failed re-read "
        'keeps the page', () async {
      await open();
      final hold = server.holds[_gallerySign] = Completer<void>();
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_gallerySign) == 2,
          "premise: the return's re-read is signing");
      server.fails.add(_profiles);
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_profiles) == 3,
          'premise: the second return asked for a re-read');
      await settled();
      await quiet();
      expect(c.read(page).hasError, isFalse,
          reason: 'THE defect (REVIEW_W45c N1): "Could not load this '
              'client" over data no write had changed');
      hold.complete();
      await quiet();
      expect(c.read(page).hasError, isFalse,
          reason: 'the superseded read ending changes nothing');
      expect(c.read(page).requireValue['progress_photos'], hasLength(1));
    });

    test(
        "CONTROL: a write's re-read out across two returns still ends in "
        'the error (W45c F1 (b) stays closed)', () async {
      await open();
      planAssigned();
      final hold = server.holds[_weights] = Completer<void>();
      rereadClientPageAfterWrite(c, _client);
      await until(() => server.count(_weights) == 2,
          "premise: the write's re-read is out, past its signing");
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_weights) == 3,
          'premise: the first return asked for a re-read');
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_weights) == 4,
          'premise: the second return asked for a re-read');
      server.fails.add(_weights);
      hold.complete();
      await settled();
      await quiet();
      expect(c.read(page).hasError, isTrue,
          reason: "a write's read and the reads that superseded it are "
              'never a return\'s: the pre-write page is not kept');
    });
  });

  group('N2 · a superseded return read does not mark the page kept', () {
    test(
        "a return's read that a write superseded fails late: a 5-minute "
        'return does not read the page again', () async {
      await open();
      final first = server.holds[_weights] = Completer<void>();
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_weights) == 2,
          "premise: the return's re-read is out, past its signing");
      final second = server.holds[_weights] = Completer<void>();
      planAssigned();
      // What the sheets do once their write is saved.
      rereadClientPageAfterWrite(c, _client);
      await until(() => server.count(_weights) == 3,
          "premise: the write's re-read is out, past its signing");
      expect(server.count(_profiles), 3, reason: 'premise');
      // The superseded return's read fails while the write's is out.
      server.fails.add(_weights);
      first.complete();
      await quiet();
      expect(c.read(page).isLoading, isTrue,
          reason: "premise: the write's read is still out");
      server.fails.remove(_weights);
      second.complete();
      await settled();
      await quiet();
      expect(c.read(page).hasError, isFalse, reason: 'premise');
      expect(c.read(page).requireValue['nutrition_plan'], isNotNull,
          reason: "premise: the write's read landed");
      await awayFor(const Duration(minutes: 5));
      await quiet();
      expect(server.count(_profiles), 3,
          reason: 'THE defect (REVIEW_W45c N2): the superseded read marked '
              "the page kept after the write's read had cleared the mark, so "
              'a 5-minute return read a page signed 5 minutes ago again');
      expect(server.count(_gallerySign), 3);
    });

    test(
        'CONTROL: the current return read that fails still marks the page '
        'kept (W45c F2)', () async {
      await open();
      server.fails.add(_weights);
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_weights) == 2, 'premise: read again');
      await settled();
      expect(c.read(page).hasError, isFalse, reason: 'premise: kept (B1)');
      server.fails.remove(_weights);
      await awayFor(const Duration(minutes: 5));
      await until(() => server.count(_profiles) == 3,
          'a kept page is read again on the next return, whatever the age');
      await settled();
      expect(c.read(page).hasError, isFalse);
    });
  });
}
