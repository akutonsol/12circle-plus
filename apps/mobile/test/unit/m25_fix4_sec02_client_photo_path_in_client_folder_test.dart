import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/two_coach_postgrest.dart';

// Mission 25 · FIX4 · M25-SEC-02 (item4 REVIEW_ITEM4_SECURITY): the coach's
// client page signed whatever path the client's own progress_photo_logs row
// named — the class PS-I4-18 closed in chat.
//
// Storage lets a coach read EVERY active client's folder (137,
// is_active_coach_of), and a client may write their own log row with any
// `storage_path`. So client X's row naming `<clientY>/front.jpg` had the
// coach's device sign Y's photo and show it on X's page as X's progress
// photo.
//
// The app's only writer of those rows (Body Progress, progress_screen.dart
// `_pickAndUploadPhoto`) stores `<uid>/gallery_<ts>.<ext>` with `user_id =
// uid`. Now a row's path is signed only when it is inside the client's own
// folder (`<clientId>/…`, nested allowed; no empty, "." or ".." segment);
// any other path is not asked for at all, the row shows the existing "Couldn't open" state (it is marked as
// a failed signature, M24 · M23-NF-08), and it is recorded once per load
// without the path. No new text.
//
// Harness: m18_coach_photo_sign_failure_recorded_test's (two coaches on one
// fake, support/two_coach_postgrest.dart). Each gallery signature is a POST
// keyed by the file name. MOCKED.
// HOW TO SEE IT FAIL: coach_ecosystem_provider.dart from
// cplus-run/mission25/impl/FIX4/before/ (logs/SEC-02_before.log).

const _client = 'cl-x';
const _other = 'cl-y';
const _origin = 'clientDetailProvider.photoOutsideClientFolder';

void main() {
  late TwoCoachPostgrest server;
  late ProviderContainer c;
  final reported = <AppFailure>[];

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
    setFailureSink(reported.add);
    await signInAs(memberA);
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    ]);
    c.listen(currentUserProvider, (_, __) {});
    await until(() => c.read(currentUserProvider)?.id == memberA, 'A');
    await pumpEventQueue();
    server.seed('user_profiles', memberA, [
      {'id': _client, 'first_name': 'Xena'}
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

  Iterable<AppFailure> refusals() => reported.where((f) => f.origin == _origin);

  test(
      "THE defect: a row naming another client's photo is not signed; it "
      'shows "Couldn\'t open", recorded once without the path', () async {
    gallery([
      '$_client/gallery_1.jpg',
      '$_other/theirs.jpg',
      '$_other/gallery_2.jpg',
    ]);
    server.photos
      ..add('$_client/gallery_1.jpg')
      ..add('$_other/theirs.jpg')
      ..add('$_other/gallery_2.jpg');
    final d = await page();
    final photos = photosOf(d);
    expect(server.calls, isNot(contains('POST theirs.jpg:$memberA')),
        reason: "THE defect: the coach's device signed another client's "
            'photo for this page');
    expect(server.calls, isNot(contains('POST gallery_2.jpg:$memberA')));
    expect(photos[1]['url'], isNull,
        reason: "THE defect: Y's photo was shown as X's progress photo");
    expect(photos[2]['url'], isNull);
    expect(photos[1][clientPhotoSignFailed], isTrue,
        reason: 'the existing "Couldn\'t open" state (M23-NF-08)');
    expect(photos[2][clientPhotoSignFailed], isTrue);
    expect(refusals(), hasLength(1), reason: 'recorded once per load');
    expect(refusals().single.error.toString(), isNot(contains(_other)),
        reason: 'never the path');
    expect(reported.map((f) => f.origin), [_origin],
        reason: 'not as a storage outage');
  });

  test('control: the client\'s own photo is signed as before', () async {
    gallery(['$_client/gallery_1.jpg']);
    server.photos.add('$_client/gallery_1.jpg');
    final d = await page();
    final photo = photosOf(d).single;
    expect(server.calls, contains('POST gallery_1.jpg:$memberA'));
    expect(photo['url'], contains('gallery_1.jpg'));
    expect(photo.containsKey(clientPhotoSignFailed), isFalse);
    expect(reported, isEmpty);
  });

  test(
      'a nested path inside the client\'s own folder is the client\'s: '
      'signed as before (an older shape)', () async {
    gallery(['$_client/2026-01/front.jpg']);
    server.photos.add('$_client/2026-01/front.jpg');
    final d = await page();
    final photo = photosOf(d).single;
    expect(server.calls, contains('POST front.jpg:$memberA'));
    expect(photo['url'], contains('$_client/2026-01/front.jpg'));
    expect(photo.containsKey(clientPhotoSignFailed), isFalse);
    expect(reported, isEmpty);
  });

  test(
      'outside the client\'s folder: a prefix look-alike, a climb out with '
      '"..", a "." or empty segment, a bare name, the folder itself and a '
      'leading slash are refused', () async {
    gallery([
      '${_client}z/gallery_2.jpg',
      '$_client/../$_other/gallery_1.jpg',
      '$_client/./gallery_5.jpg',
      '$_client//gallery_6.jpg',
      'gallery_3.jpg',
      '$_client/',
      '/$_client/gallery_4.jpg',
    ]);
    server.photos.addAll([
      '${_client}z/gallery_2.jpg',
      '$_client/../$_other/gallery_1.jpg',
      '$_client/./gallery_5.jpg',
      '$_client//gallery_6.jpg',
      'gallery_3.jpg',
      '/$_client/gallery_4.jpg',
    ]);
    final d = await page();
    expect(server.calls.where((k) => k.startsWith('POST gallery_')), isEmpty,
        reason: 'none of them is signed');
    // M25 · FIX6 · TIA-08: the page is full, so the two `everyElement`s
    // below cannot pass over a page that dropped refused rows. It shows
    // [kClientPagePhotos] (6) of the seven: the seventh row, the leading
    // slash, is past the page's window and was never looked at here. It has
    // a test of its own (below).
    expect(photosOf(d), hasLength(kClientPagePhotos),
        reason: 'premise: every refused row on the page is still shown');
    expect([for (final p in photosOf(d)) p['url']], everyElement(isNull));
    expect([for (final p in photosOf(d)) p[clientPhotoSignFailed]],
        everyElement(isTrue));
    expect(refusals(), hasLength(1), reason: 'once per load');
  });

  // M25 · FIX6 · TIA-08: the leading slash was the seventh row above, past
  // the page's six: alone, it is on the page, and refused.
  test('a leading slash, alone on the page: refused, not signed', () async {
    gallery(['/$_client/gallery_4.jpg']);
    server.photos.add('/$_client/gallery_4.jpg');
    final d = await page();
    expect(photosOf(d), hasLength(1), reason: 'premise: on the page');
    expect(server.calls.where((k) => k.startsWith('POST gallery_')), isEmpty,
        reason: 'not signed');
    expect(photosOf(d).single['url'], isNull);
    expect(photosOf(d).single[clientPhotoSignFailed], isTrue);
    expect(refusals(), hasLength(1), reason: 'recorded once');
  });

  test(
      'control: a photo of the client that is not there is still "missing", '
      'not refused', () async {
    gallery(['$_client/gone.jpg']);
    final d = await page();
    expect(photosOf(d).single['url'], isNull);
    expect(photosOf(d).single.containsKey(clientPhotoSignFailed), isFalse);
    expect(reported, isEmpty);
  });

  test('a later load records its own refusal again (once per load)', () async {
    gallery(['$_other/theirs.jpg']);
    server.photos.add('$_other/theirs.jpg');
    await page();
    expect(refusals(), hasLength(1));
    final reads = server.count('GET progress_photo_logs:$memberA');
    c.invalidate(clientDetailProvider(_client));
    await until(
        () =>
            server.count('GET progress_photo_logs:$memberA') > reads &&
            !c.read(clientDetailProvider(_client)).isLoading,
        'the re-read');
    expect(refusals(), hasLength(2));
    expect(server.calls, isNot(contains('POST theirs.jpg:$memberA')));
  });
}
