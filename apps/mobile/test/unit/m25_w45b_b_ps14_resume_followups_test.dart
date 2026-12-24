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

// Mission 25 · W45b · B1, B2, B3, B5(b) (REVIEW_W5 F1, F2, F3, F7(b)):
// follow-ups on W5's PS-I4-14 (the coach's client page read again when the
// app returns ≥ 50 minutes after its photos were signed).
//
// B1 · A re-read that the RETURN asked for, and that failed, replaced a page
//      that was showing with the dead-end "Could not load this client" (no
//      retry, OD-M18-65). BASE never re-read, so the page stayed. Now such a
//      failure is recorded and the page that was showing is kept (BASE's own
//      outcome: its photos may not load). A re-read a write asks for, and a
//      client this coach can no longer read (D6), still end in the error.
// B2 · A first read whose signing was out across the background had no
//      signing time yet when the app returned, so nothing was read again,
//      and the URLs it then kept were already old. The return now ages the
//      page from the signing's start while the signing is out.
// B3 · A client page this coach can no longer read (D6) was recorded under
//      the outage origin; it is now `clientDetailProvider.noProfile`, as the
//      assessment records `clientAssessmentProvider.notActiveCoach`.
// B5(b) · Another coach signing in around a return reads nothing as either.
//
// Nothing new is said. Time comes from `localNow()` (`localDayClock`).
// Harness: m25_w5_ps14_coach_client_photos_resign_test.dart's. MOCKED.
// HOW TO SEE IT FAIL: coach_ecosystem_provider.dart from
// cplus-run/mission25/impl/W45b/before/ (logs/B_before.log).

const _client = 'cl-w45b';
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
  Iterable<AppFailure> records(String origin) =>
      reported.where((f) => f.origin == origin);

  /// Opens the page (without waiting for it).
  void start() {
    c.read(openClientPagesProvider).opened(_client, memberA);
    c.listen(page, (_, __) {});
  }

  Future<void> open() async {
    start();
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

  group('B1 · a failed re-read the return asked for', () {
    test('keeps the page that was showing, and is recorded', () async {
      await open();
      final shown = c.read(page).requireValue;
      server.fails.add(_weights);
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_gallerySign) == 2,
          'premise: the page is read again on return');
      await until(() => server.count(_weights) == 2, 'premise: and it fails');
      await settled();
      expect(c.read(page).hasError, isFalse,
          reason: 'THE defect: the page that was showing became "Could not '
              'load this client" (no retry)');
      expect(c.read(page).requireValue, same(shown),
          reason: 'the page that was showing, as on BASE');
      expect(records('clientDetailProvider'), hasLength(1),
          reason: 'the failed re-read is recorded');
      expect(reported, hasLength(1));
    });

    test('control: a re-read a write asks for still ends in the error',
        () async {
      await open();
      server.fails.add(_weights);
      c.invalidate(page);
      await until(() => server.count(_weights) == 2, 'premise: read again');
      await settled();
      expect(c.read(page).hasError, isTrue,
          reason: 'unchanged: only the return keeps the page');
      expect(records('clientDetailProvider'), hasLength(1));
    });

    test(
        'control: a client this coach can no longer read (D6) on return: '
        'the error, recorded as noProfile', () async {
      await open();
      server.seed('user_profiles', memberA, []);
      await awayFor(const Duration(minutes: 70));
      await until(() => server.count(_profiles) == 2, 'premise: read again');
      await settled();
      expect(c.read(page).hasError, isTrue,
          reason: 'the server no longer lets this coach read the client: '
              'its page is not kept');
      expect(records('clientDetailProvider.noProfile'), hasLength(1),
          reason: 'B3: a refusal, not an outage');
      expect(records('clientDetailProvider'), isEmpty);
    });
  });

  group('B2 · a signing out across the background', () {
    test('is read again on return, aged from the signing\'s start', () async {
      final hold = server.holds[_gallerySign] = Completer<void>();
      start();
      await until(() => server.count(_gallerySign) == 1,
          'premise: the signature is out');
      away();
      await back(const Duration(minutes: 70));
      hold.complete();
      await until(
          () => server.count(_gallerySign) == 2,
          'THE defect: no signing time yet on return, so nothing was read '
          'again; the URLs then kept were 70 minutes old');
      await settled();
      expect(c.read(page).requireValue['progress_photos'], hasLength(1));
      expect(reported, isEmpty);
    });

    test('control: back after 10 minutes, not read again', () async {
      final hold = server.holds[_gallerySign] = Completer<void>();
      start();
      await until(() => server.count(_gallerySign) == 1, 'premise');
      away();
      await back(const Duration(minutes: 10));
      hold.complete();
      await settled();
      await quiet();
      expect(server.count(_gallerySign), 1);
      expect(server.count(_profiles), 1);
    });
  });

  group('B5(b) · another coach around a return', () {
    test('B signs in while the page is away: nothing is read as A or B',
        () async {
      await open();
      away();
      await signOut();
      await signInAs(memberB);
      await until(() => c.read(currentUserProvider)?.id == memberB, 'B');
      await back(const Duration(minutes: 70));
      await quiet();
      expect(server.count('GET user_profiles:$memberB'), 0);
      expect(server.count('POST g1.jpg:$memberB'), 0);
      expect(server.count(_profiles), 1);
      expect(server.count(_gallerySign), 1);
      expect(reported, isEmpty);
    });

    test(
        'B signs in while the return\'s re-read is out, which then fails: '
        'nothing is recorded or read as B', () async {
      await open();
      final hold = server.holds[_weights] = Completer<void>();
      server.fails.add(_weights);
      await awayFor(const Duration(minutes: 70));
      await until(
          () => server.count(_weights) == 2, 'premise: the re-read is out');
      await signOut();
      await signInAs(memberB);
      await until(() => c.read(currentUserProvider)?.id == memberB, 'B');
      hold.complete();
      await quiet();
      expect(reported, isEmpty, reason: "A's failure is not B's outage");
      expect(server.count('GET user_profiles:$memberB'), 0);
      expect(c.read(page).error, isA<ClientPageLeft>());
    });
  });
}
