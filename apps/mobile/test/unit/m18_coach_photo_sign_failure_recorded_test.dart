import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/two_coach_postgrest.dart';

// Mission 18 · CL-8 (completeness sweep): the coach's client page hid a
// failed progress-photo signature.
//
// `clientDetailProvider` signs each gallery photo with
// `try { createSignedUrl … } catch (_) {}`, and the one request for the
// client's three onboarding photos the same way. A signature that failed
// (network, policy, 5xx) left a blank grey tile, or no "Day 1" photos, and
// nothing was recorded. The member's own Progress screen tells a missing
// photo apart from a failed one (P0-FL-60). A failure is now recorded, once
// per load and kind (as M18 OA-6 does for intake); "not found" is still just
// a missing photo, and what the page draws is unchanged.
//
// Harness: client_baseline_photos_one_request_test.dart's (two coaches on
// one fake, support/two_coach_postgrest.dart). MOCKED.
// HOW TO SEE IT FAIL: coach_ecosystem_provider.dart from
// cplus-run/mission18/before_copies/cl8/ (failfirst/m18_cl8_prefix.log).

const _client = 'cl-1';

void main() {
  late TwoCoachPostgrest server;
  late ProviderContainer c;
  final reported = <String>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = TwoCoachPostgrest();
    await initTwoMemberSupabase(server);
  });

  Future<void> until(bool Function() ok, String what) async {
    for (var i = 0; i < 400 && !ok(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(ok(), isTrue, reason: 'never: $what');
  }

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink((f) => reported.add(f.origin));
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
    resetFailureSink();
    c.dispose();
  });

  void gallery(List<String> paths) =>
      server.seed('progress_photo_logs', memberA, [
        for (final (i, p) in paths.indexed)
          {
            'id': 'ph-$i',
            'user_id': _client,
            'storage_path': p,
            'logged_at': '2026-11-0${i + 1}T10:00:00Z',
          }
      ]);

  Future<Map<String, dynamic>> page() async {
    final p = clientDetailProvider(_client);
    c.read(openClientPagesProvider).opened(_client, memberA);
    c.listen<AsyncValue<Object?>>(p, (_, __) {});
    await until(() => c.read(p) is! AsyncLoading, 'the page');
    return c.read(p).requireValue;
  }

  List<Map<String, dynamic>> photosOf(Map<String, dynamic> d) =>
      (d['progress_photos'] as List).cast<Map<String, dynamic>>();

  test('gallery signatures that fail are recorded, once per load', () async {
    gallery(['$_client/a.jpg', '$_client/b.jpg']);
    server.fails
      ..add('POST a.jpg:$memberA')
      ..add('POST b.jpg:$memberA');
    final d = await page();
    expect(photosOf(d).map((m) => m['url']), [null, null],
        reason: 'premise: neither photo could be signed');
    expect(reported, ['clientDetailProvider.signPhoto'],
        reason: 'THE defect: a failed signature was a blank tile, recorded '
            'nowhere');
  });

  test('control: a photo that is not there is not a failure', () async {
    gallery(['$_client/gone.jpg']);
    final d = await page();
    expect(photosOf(d).single['url'], isNull,
        reason: 'premise: the storage API answered "not found"');
    expect(reported, isEmpty);
  });

  test('control: a signed photo has its URL, nothing recorded', () async {
    gallery(['$_client/a.jpg']);
    server.photos.add('$_client/a.jpg');
    final d = await page();
    expect(photosOf(d).single['url'], contains('a.jpg'));
    expect(reported, isEmpty);
  });

  test("the onboarding photos' request failing is recorded", () async {
    server.fails.add('POST progress-photos:$memberA');
    final d = await page();
    expect(d['onboarding_photos'] as Map, isEmpty,
        reason: 'premise: no Day 1 photos, as before');
    expect(reported, ['clientDetailProvider.signOnboardingPhotos'],
        reason: 'THE defect: a failed request looked like a client with no '
            'starting photos, recorded nowhere');
  });

  // M18 · review_post PL-7: the failure was recorded before the account was
  // checked, so a coach who signed out (or another who signed in) while a
  // signature was in flight was recorded as a storage outage. The account is
  // checked first now; the read ends as "account changed", as everywhere else
  // on this page.
  // HOW TO SEE IT FAIL: failfirst/m18_post_pl7_prefix.log.
  group('another account by the time a signature fails: not an outage', () {
    Future<void> switchDuring(String key) async {
      final hold = server.holds[key] = Completer<void>();
      final p = clientDetailProvider(_client);
      c.read(openClientPagesProvider).opened(_client, memberA);
      c.listen<AsyncValue<Object?>>(p, (_, __) {});
      await until(() => server.calls.contains(key), 'the signature sent');
      await signInAs(memberB);
      await until(() => c.read(currentUserProvider)?.id == memberB, 'B');
      hold.complete();
      await pumpEventQueue();
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    test('a gallery signature', () async {
      gallery(['$_client/a.jpg']);
      server.fails.add('POST a.jpg:$memberA');
      await switchDuring('POST a.jpg:$memberA');
      expect(reported, isNot(contains('clientDetailProvider.signPhoto')));
    });

    test("the onboarding photos' request", () async {
      server.fails.add('POST progress-photos:$memberA');
      await switchDuring('POST progress-photos:$memberA');
      expect(reported,
          isNot(contains('clientDetailProvider.signOnboardingPhotos')));
    });
  });
}
