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

// Mission 25 · W5 · PS-I4-14, the coach_ecosystem_provider.dart part
// (item4/REVIEW_I4_PAGINATION_STORAGE.md §1 I4-14; the Body Progress and
// intake parts are W2's).
//
// The coach's client page signs the client's progress photos and Day 1
// photos for 3600 s, and held those URLs for as long as the page was open.
// Left in the background for more than an hour and brought back, every photo
// not already in the image cache failed to load ("Couldn't open").
//
// Now, back in the foreground ≥ 50 minutes after the signing (or with the
// clock set back before it), a page that shows a signed photo is read again,
// as a write on the page already re-reads it (M23 · D-09's 50 minutes,
// chat_screen.dart `_resignAfter`). The logged assessment read is its own
// provider and is not asked again. Nothing new is said.
//
// Time comes from `localNow()` (`localDayClock`, the app's clock seam).
// Harness: two coaches on one fake (support/two_coach_postgrest.dart). MOCKED.
// HOW TO SEE IT FAIL: coach_ecosystem_provider.dart from
// cplus-run/mission25/impl/W5/before/.

const _client = 'cl-ps14';
const _profiles = 'GET user_profiles:$memberA';
const _gallerySign = 'POST g1.jpg:$memberA';
const _baselineSign = 'POST progress-photos:$memberA';
const _assessment = 'POST rpc/get_client_assessment:$memberA';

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
  });

  tearDown(() {
    localDayClock = DateTime.now;
    resetFailureSink();
    c.dispose();
  });

  void withGalleryPhoto() {
    server.seed('progress_photo_logs', memberA, [
      {
        'id': 'p1',
        'user_id': _client,
        'storage_path': '$_client/g1.jpg',
        'logged_at': '2026-12-09T08:00:00Z',
      }
    ]);
    server.photos.add('$_client/g1.jpg');
  }

  final page = clientDetailProvider(_client);

  /// Opens the page and waits for it; returns the subscription.
  Future<ProviderSubscription<AsyncValue<Map<String, dynamic>>>> open() async {
    c.read(openClientPagesProvider).opened(_client, memberA);
    final sub = c.listen(page, (_, __) {});
    await until(() => c.read(page).hasValue, 'the page');
    return sub;
  }

  /// Away and back: the app is hidden, then resumed [after] later.
  Future<void> awayFor(Duration after) async {
    final b = TestWidgetsFlutterBinding.instance;
    b.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    b.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    b.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    now = now.add(after);
    b.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    b.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    b.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await quiet();
  }

  test('70 minutes away: the photos are signed again, the assessment is not',
      () async {
    withGalleryPhoto();
    server.photos.add('$_client/front.jpg');
    await open();
    // M25 · W45b · B5(a) (REVIEW_W5 F7(a)): the assessment is listened to,
    // as the page watches it, so "not read again" below can fail.
    c.listen(clientAssessmentProvider(_client), (_, __) {});
    await until(() => server.count(_assessment) == 1,
        'premise: the assessment read once, at the open');
    expect(server.count(_gallerySign), 1, reason: 'premise');
    expect(server.count(_baselineSign), 1, reason: 'premise');
    await awayFor(const Duration(minutes: 70));
    await until(() => server.count(_gallerySign) == 2,
        'THE defect: the expired URLs were held; nothing was signed again');
    await until(() => c.read(page).hasValue && !c.read(page).isLoading,
        'the page read again');
    expect(server.count(_baselineSign), 2,
        reason: 'the Day 1 photos are signed again too');
    final d = c.read(page).requireValue;
    expect((d['progress_photos'] as List).single['url'], contains('g1.jpg'));
    expect((d['onboarding_photos'] as Map)['front'], contains('front.jpg'));
    expect(server.count(_assessment), 1,
        reason: 'no logged assessment read is added');
    expect(reported, isEmpty);
  });

  test('exactly 50 minutes away: signed again', () async {
    withGalleryPhoto();
    await open();
    await awayFor(const Duration(minutes: 50));
    await until(() => server.count(_gallerySign) == 2, 'signed again');
  });

  test('control: 49 minutes away, nothing is read again', () async {
    withGalleryPhoto();
    await open();
    await awayFor(const Duration(minutes: 49));
    expect(server.count(_profiles), 1);
    expect(server.count(_gallerySign), 1);
  });

  test('the clock set back before the signing: signed again', () async {
    withGalleryPhoto();
    await open();
    await awayFor(const Duration(minutes: -5));
    await until(() => server.count(_gallerySign) == 2, 'signed again');
  });

  test('control: a page with no photo is not read again', () async {
    await open();
    await awayFor(const Duration(minutes: 70));
    expect(server.count(_profiles), 1,
        reason: 'nothing on it expires: no read is added');
  });

  test('control: a closed page is not read again', () async {
    withGalleryPhoto();
    final sub = await open();
    sub.close();
    c.read(openClientPagesProvider).closed(_client, memberA);
    await quiet();
    await awayFor(const Duration(minutes: 70));
    expect(server.count(_profiles), 1);
    expect(server.count(_gallerySign), 1);
  });

  test('read again once per return, from the new signing', () async {
    withGalleryPhoto();
    await open();
    await awayFor(const Duration(minutes: 70));
    await until(() => server.count(_gallerySign) == 2, 'signed again');
    await until(() => !c.read(page).isLoading, 'settled');
    await awayFor(const Duration(minutes: 10));
    expect(server.count(_gallerySign), 2,
        reason: '10 minutes after the new signing: nothing more');
  });
}
