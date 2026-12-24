import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/member_switch_server.dart';

// Mission 25 · W2 · PS-I4-20 (b), the progress_screen.dart part
// (item4/REVIEW_I4_PAGINATION_STORAGE.md §1 I4-20).
//
// Body Progress signed its gallery photos one request at a time: ten logged
// photos were ten sign requests, one after another, on every load. The
// baselines were already signed in ONE request (M23 · E-19). The gallery
// photos are now too: one `createSignedUrlsResult` over their paths, each
// path answered on its own, by the same rules as before:
//  - signed → shown;
//  - storage-api's "does not exist" answer ([isMissingSignedUrl]) → the
//    photo is gone (its row, "not in storage", recorded per photo);
//  - any other answer for a path → that photo could not be opened (recorded);
//  - the request itself failing → every gallery photo could not be opened
//    (recorded once), as the baselines' request already does.
// Nothing a member sees changes.
//
// (c) — the intake probe's up-to-15 sequential signs — is NOT changed: its
// count is a pinned premise (m18_intake_photo_probe_failure_recorded_test,
// m24_p5_intake_probe_missing_rule_test: `expect(server.probes, 15)`).
//
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission25/impl/W2/before/.

class _Server extends MemberSwitchServer {
  /// A batch sign that names a gallery photo answers 500.
  bool galleryBatchFails = false;

  @override
  void reset() {
    super.reset();
    galleryBatchFails = false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (galleryBatchFails &&
        request.method == 'POST' &&
        request.url.path == '/storage/v1/object/sign/progress-photos' &&
        '${(jsonDecode((request as http.Request).body) as Map)['paths']}'
            .contains('gallery_')) {
      seen.add(SeenRequest('POST', 'sign/progress-photos', memberA,
          request.url.queryParameters, jsonDecode(request.body)));
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(
              {'statusCode': '500', 'error': 'x', 'message': 'SECRET'}))),
          500,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  String gallery(int i) => '$memberA/gallery_$i.jpg';

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
    final now = DateTime.now().toUtc();
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'weight_kg': 80.0, 'weight_goal_kg': 75.0}
        ],
      },
      'weight_logs': {memberA: []},
      'body_measurements': {memberA: []},
      // Newest first, as the screen reads them.
      'progress_photo_logs': {
        memberA: [
          for (var i = 10; i >= 1; i--)
            {
              'id': 'p$i',
              'storage_path': gallery(i),
              'side': 'front',
              'logged_at':
                  now.subtract(Duration(days: 11 - i)).toIso8601String(),
            },
        ],
      },
    });
    server.objects.add('$memberA/front.jpg');
    for (var i = 1; i <= 10; i++) {
      server.objects.add(gallery(i));
    }
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openPhotos(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 6000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(home: ProgressScreen(initialTab: 2))));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  /// Every sign request: the one batch POST (`sign/progress-photos`), or one
  /// single sign per path (`sign/progress-photos/<path>`).
  List<SeenRequest> signs() => [
        for (final r in server.seen)
          if (r.target.startsWith('sign/')) r
      ];

  List<String> batchPaths(SeenRequest r) =>
      ((r.body as Map)['paths'] as List).cast<String>();

  List<String> shown(WidgetTester t) => t
      .widgetList<Image>(find.byType(Image))
      .map((i) => i.image)
      .whereType<NetworkImage>()
      .map((i) => i.url)
      .toList();

  testWidgets(
      'THE defect: ten gallery photos were ten sign requests; they are one',
      (t) async {
    await openPhotos(t);
    expect(signs().length, 2,
        reason: 'THE defect: one request for the baselines, then one per '
            'gallery photo (${signs().map((r) => r.target).toList()})');
    expect(signs().every((r) => r.target == 'sign/progress-photos'), isTrue,
        reason: 'batch requests only');
    expect(batchPaths(signs().last).toSet(),
        {for (var i = 1; i <= 10; i++) gallery(i)});
    expect(signs().every((r) => r.who == memberA), isTrue);
    for (var i = 1; i <= 10; i++) {
      expect(shown(t).where((u) => u.contains('gallery_$i.jpg?')), isNotEmpty,
          reason: 'gallery photo $i is shown');
    }
    expect(find.text("Couldn't load some of your photos"), findsNothing);
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets(
      'CONTROL (rules kept): a photo that is gone and one that cannot be '
      'signed are each answered on their own; the rest are shown', (t) async {
    server.objects.remove(gallery(3));
    server.unsignable.add(gallery(5));
    await openPhotos(t);
    expect(shown(t).where((u) => u.contains('gallery_3.jpg')), isEmpty);
    expect(shown(t).where((u) => u.contains('gallery_5.jpg')), isEmpty);
    expect(shown(t).where((u) => u.contains('gallery_7.jpg?')), isNotEmpty);
    expect(find.text("Couldn't load some of your photos"), findsOneWidget,
        reason: 'the one that could not be opened');
    expect(reported.map((f) => f.origin).toList(),
        everyElement('ProgressScreen.openPhoto'));
    expect(reported.map((f) => '${f.error}'),
        contains('Bad state: a logged photo is not in storage'),
        reason: 'the gone one, as before');
    expect(reported, hasLength(2), reason: 'one record per photo, as before');
    expect(find.textContaining('SECRET'), findsNothing);
    await close(t);
  });

  testWidgets(
      'the gallery\'s request itself fails: every gallery photo could not be '
      'opened, recorded once; the baselines are unaffected', (t) async {
    server.galleryBatchFails = true;
    await openPhotos(t);
    expect(shown(t).where((u) => u.contains('gallery_')), isEmpty);
    expect(shown(t).where((u) => u.contains('front.jpg')), isNotEmpty,
        reason: 'the baseline request answered');
    expect(find.text("Couldn't load some of your photos"), findsOneWidget);
    expect(
        reported.map((f) => f.origin).toList(), ['ProgressScreen.openPhoto']);
    expect(find.textContaining('SECRET'), findsNothing);
    await close(t);
  });

  testWidgets('CONTROL: no gallery photo — one sign request, as M23 · E-19',
      (t) async {
    server.rows['progress_photo_logs'] = {memberA: []};
    await openPhotos(t);
    expect(signs(), hasLength(1));
    expect(reported, isEmpty);
    await close(t);
  });
}
