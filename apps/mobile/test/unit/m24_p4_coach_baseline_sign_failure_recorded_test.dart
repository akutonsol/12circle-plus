import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/two_coach_postgrest.dart';

// Mission 24 · REVIEW_P P-4 · the coach's client page, the client's Day 1
// (onboarding) photos.
//
// clientDetailProvider asks for all fifteen candidate paths in one batch sign
// and kept only the signed ones. A path answered with anything other than
// storage-api's "not there" message (M23-NF-12's shared definition) was
// dropped exactly like a missing photo, and recorded nowhere, unlike the
// member's own Body Progress (progress_screen.dart, which records it). It is
// now recorded, once per load, as the request failing already is
// (`clientDetailProvider.signOnboardingPhotos`), and without the path. What
// the page shows is unchanged: such a side still has no photo (a failed slot
// would be new UI, an owner decision).
//
// Harness: m18_coach_photo_sign_failure_recorded_test.dart's (two coaches on
// one fake, support/two_coach_postgrest.dart), whose batch sign here can
// answer a path with another message. MOCKED.
// HOW TO SEE IT FAIL: coach_ecosystem_provider.dart from
// mission24/impl/P2/before/: nothing is recorded.

const _client = 'cl-p4';

/// TwoCoachPostgrest, whose batch sign answers the paths in [failed] with
/// that message (null: neither a URL nor an error, which the storage client
/// reads as "Unknown error").
class _Server extends TwoCoachPostgrest {
  final failed = <String, String?>{};

  @override
  void reset() {
    super.reset();
    failed.clear();
  }

  /// TwoCoachPostgrest's own answer (its calls, holds and failures kept),
  /// with the paths in [failed] answered by that message instead.
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final answer = await super.send(request);
    if (failed.isEmpty ||
        request.method != 'POST' ||
        !request.url.path.endsWith('/object/sign/progress-photos') ||
        answer.statusCode != 200) {
      return answer;
    }
    final rows = jsonDecode(await answer.stream.bytesToString()) as List;
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode([
          for (final r in rows.cast<Map<String, dynamic>>())
            failed.containsKey(r['path'])
                ? {
                    'path': r['path'],
                    'signedURL': null,
                    'error': failed[r['path']]
                  }
                : r,
        ]))),
        200,
        request: request,
        headers: {'content-type': 'application/json'});
  }
}

void main() {
  late _Server server;
  late ProviderContainer c;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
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
    setFailureSink(reported.add);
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

  Iterable<AppFailure> baselineRecords() => reported
      .where((f) => f.origin == 'clientDetailProvider.signOnboardingPhotos');

  Future<Map<String, dynamic>> page() async {
    final p = clientDetailProvider(_client);
    c.read(openClientPagesProvider).opened(_client, memberA);
    c.listen<AsyncValue<Object?>>(p, (_, __) {});
    await until(() => c.read(p) is! AsyncLoading, 'the page');
    return c.read(p).requireValue;
  }

  Map<String, String> baseline(Map<String, dynamic> d) =>
      (d['onboarding_photos'] as Map).cast<String, String>();

  test('control: paths that are not there are not recorded', () async {
    server.photos.add('$_client/front.png');
    server.failed['$_client/nothing.jpg'] = 'x'; // never asked for
    final d = await page();
    expect(baseline(d).keys, ['front'], reason: 'premise');
    expect(baseline(d)['front'], contains('front.png'));
    expect(baselineRecords(), isEmpty,
        reason: '14 paths answered "not there": no photo, not a failure');
    expect(reported, isEmpty);
  });

  test('a path that failed is recorded once per load, without the path',
      () async {
    server.photos.add('$_client/front.jpg');
    server.failed
      ..['$_client/side.jpg'] = 'Internal failure'
      ..['$_client/back.heic'] = null; // "Unknown error"
    final d = await page();
    expect(baseline(d).keys, ['front'],
        reason: 'premise: the page shows what it showed before');
    expect(baselineRecords(), hasLength(1),
        reason: 'THE defect: a failed path was dropped like a missing one '
            'and recorded nowhere; and it is one record per load, not per '
            'path');
    final record = baselineRecords().single;
    final text = '$record ${record.error} ${record.context}';
    for (final leak in [_client, 'side.jpg', 'back.heic', 'http', 'token']) {
      expect(text, isNot(contains(leak)), reason: 'the record holds "$leak"');
    }
  });

  test('display unchanged: a failed path is skipped as before', () async {
    server.photos.addAll(['$_client/front.png', '$_client/back.webp']);
    server.failed
      ..['$_client/front.jpg'] = 'Internal failure'
      ..['$_client/side.jpg'] = 'Internal failure';
    final d = await page();
    expect(baseline(d), hasLength(2));
    expect(baseline(d)['front'], contains('front.png'),
        reason: 'the next extension that is signed wins, as before');
    expect(baseline(d)['back'], contains('back.webp'));
    expect(baseline(d).containsKey('side'), isFalse,
        reason: 'no failed slot: that would be new UI (owner)');
    expect(d.keys.where((k) => k.contains('fail')), isEmpty,
        reason: 'no new marker on the page');
    expect(baselineRecords(), hasLength(1));
  });

  test('another account by the time the answer arrives: not recorded',
      () async {
    server.failed['$_client/side.jpg'] = 'Internal failure';
    const key = 'POST progress-photos:$memberA';
    final hold = server.holds[key] = Completer<void>();
    final p = clientDetailProvider(_client);
    c.read(openClientPagesProvider).opened(_client, memberA);
    c.listen<AsyncValue<Object?>>(p, (_, __) {});
    await until(() => server.calls.contains(key), 'the batch sign sent');
    await signInAs(memberB);
    await until(() => c.read(currentUserProvider)?.id == memberB, 'B');
    hold.complete();
    await pumpEventQueue();
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(baselineRecords(), isEmpty, reason: "A's answer is not B's outage");
  });
}
