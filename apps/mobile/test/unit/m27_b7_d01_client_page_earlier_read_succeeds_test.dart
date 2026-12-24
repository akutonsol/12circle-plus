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

// Mission 27 · B7 · D-01 (M25-TIA-16(a)): the rows the client-page return
// tests could not have. TwoCoachPostgrest answered every request of one key
// alike (one shared hold, `fails` read when the hold is released), so in
// TIDY2 N1 test 1 and W45c F1 (b) the EARLIER read of the key (superseded)
// failed together with the return's read. Its failure alone satisfied N1's
// "the re-read failed, and it is recorded" premise, and no row had the
// earlier read SUCCEED while the later one failed, or answer after it.
// `holdsAt` / `failsAt` (B7, additive) answer each request on its own.
//
// Rows: the earlier read succeeds and the return's read fails, answered in
// order and in reverse, for a return's read out (TIDY2 N1) and a write's
// read out (W45c F1 (b)). Expected outcomes are the existing rules (W45b B1,
// W45c F1 (b) and F2, TIDY2 N1 and N2); nothing new is decided.
//
// Harness: m25_tidy2_w45c_n1n2_client_page_second_return_test.dart's. MOCKED.

const _client = 'cl-b7-d01';
const _profiles = 'GET user_profiles:$memberA';
const _weights = 'GET weight_logs:$memberA';

/// [TwoCoachPostgrest] that knows which requests are still out, and whether
/// the test holds each one on purpose (per request: `holdsAt` first).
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
    final entry = (key, holdsAt[key]?[count(key)] ?? holds[key]);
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

  /// Idle (every request answered or deliberately held), no new request for
  /// 8 rounds, at least 30 rounds (event-loop turns) and 150 ms.
  Future<void> quiet() async {
    await pumpEventQueue();
    final clock = Stopwatch()..start();
    var still = 0;
    var seen = -1;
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

  void planAssigned() => server.seed('client_nutrition_plans', memberA, [
        {
          'client_id': _client,
          'is_active': true,
          'calories_target': 2100,
        }
      ]);

  /// The page's own read failures (not a photo's signature).
  int pageFailures() =>
      reported.where((f) => f.origin == 'clientDetailProvider').length;

  /// Holds the [n]-th read of weight_logs on its own.
  Completer<void> holdRead(int n) =>
      (server.holdsAt[_weights] ??= {})[n] = Completer<void>();

  group("D-01 · TIDY2 N1's form: a return's read out, a second return", () {
    test(
        'the earlier read succeeds, then the return\'s read fails: the page '
        'is kept, the one failure is recorded, and the next return reads it '
        'again', () async {
      await open();
      final hold = server.holds[_weights] = Completer<void>();
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_weights) == 2,
          "premise: the return's re-read is out, past its signing");
      server.failsAt[_weights] = {3};
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_weights) == 3,
          'premise: the second return asked for a re-read');
      hold.complete();
      await settled();
      await quiet();
      expect(pageFailures(), 1,
          reason: "the return's read failed and is recorded; the earlier "
              'read succeeded (it is not what recorded a failure)');
      expect(c.read(page).hasError, isFalse,
          reason: "TIDY2 N1: the return's failed read keeps the page");
      expect(c.read(page).requireValue['progress_photos'], hasLength(1));
      expect(server.count(_profiles), 3, reason: 'no loop');
      server.holds.remove(_weights);
      await awayFor(const Duration(minutes: 5));
      await until(() => server.count(_profiles) == 4,
          'W45c F2: a kept page is read again on the next return');
      await settled();
      expect(c.read(page).hasError, isFalse);
    });

    test(
        "the return's read fails first, the earlier read succeeds after it: "
        'the page stays kept, and the next return reads it again', () async {
      await open();
      final second = holdRead(2);
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_weights) == 2,
          "premise: the return's re-read is out, past its signing");
      final third = holdRead(3);
      server.failsAt[_weights] = {3};
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_weights) == 3,
          'premise: the second return asked for a re-read');
      third.complete();
      await settled();
      await quiet();
      expect(pageFailures(), 1, reason: "premise: the return's read failed");
      expect(c.read(page).hasError, isFalse, reason: 'kept (TIDY2 N1)');
      second.complete();
      await quiet();
      expect(c.read(page).hasError, isFalse,
          reason: 'the superseded read ending changes nothing');
      expect(c.read(page).requireValue['progress_photos'], hasLength(1));
      expect(server.count(_profiles), 3, reason: 'no loop');
      await awayFor(const Duration(minutes: 5));
      await until(
          () => server.count(_profiles) == 4,
          "W45c F2: the page is still kept: the superseded read's success "
          "does not clear the current read's mark (TIDY2 N2's rule, the "
          'success side)');
      await settled();
      expect(c.read(page).hasError, isFalse);
    });
  });

  group("D-01 · W45c F1 (b)'s form: a write's read out, then a return", () {
    test(
        "the write's read succeeds, then the return's read fails: the page "
        'ends in the error, not the pre-write page (F1 (b))', () async {
      await open();
      expect(c.read(page).requireValue['nutrition_plan'], isNull,
          reason: 'premise: no plan yet');
      planAssigned();
      final hold = server.holds[_weights] = Completer<void>();
      rereadClientPageAfterWrite(c, _client);
      await until(() => server.count(_weights) == 2,
          "premise: the write's re-read is out, past its signing");
      server.failsAt[_weights] = {3};
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_weights) == 3,
          'premise: the return asked for a re-read too');
      hold.complete();
      await settled();
      await quiet();
      expect(pageFailures(), 1,
          reason: "the return's read failed; the write's read succeeded");
      expect(c.read(page).hasError, isTrue,
          reason: "F1 (b): a write's read and the read that superseded it "
              'are never a return\'s: the pre-write page is not kept');
    });

    test(
        "the return's read fails first, the write's read succeeds after it: "
        'the page stays in the error', () async {
      await open();
      planAssigned();
      final second = holdRead(2);
      rereadClientPageAfterWrite(c, _client);
      await until(() => server.count(_weights) == 2,
          "premise: the write's re-read is out, past its signing");
      final third = holdRead(3);
      server.failsAt[_weights] = {3};
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_weights) == 3,
          'premise: the return asked for a re-read too');
      third.complete();
      await settled();
      await quiet();
      expect(c.read(page).hasError, isTrue, reason: 'F1 (b)');
      second.complete();
      await quiet();
      expect(c.read(page).hasError, isTrue,
          reason: 'the superseded read ending changes nothing');
      expect(pageFailures(), 1);
    });
  });

  test('the fake: with holdsAt / failsAt empty, a key answers as before',
      () async {
    await open();
    expect(server.holdsAt, isEmpty);
    expect(server.failsAt, isEmpty);
    server.fails.add(_weights);
    await awayFor(const Duration(minutes: 70));
    await until(() => server.count(_weights) == 2, 'read again');
    await settled();
    expect(pageFailures(), 1, reason: '`fails` still fails every request');
    expect(c.read(page).hasError, isFalse, reason: 'kept (W45b B1)');
  });
}
