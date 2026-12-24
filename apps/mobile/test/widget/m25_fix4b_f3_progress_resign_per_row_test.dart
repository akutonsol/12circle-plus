import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/member_switch_server.dart';

// Mission 25 · FIX4b · F3 (REVIEW_FIX4 F3; lead ruling: per row: a failed
// row keeps what is shown for it, and the signing time moves only when every
// photo signed. The coach page differs: cplus-run/mission25/impl/FIX4b/
// notes.md, lead note 1; M25 · TIDY3, REVIEW_FIX4b R-2). FIX4 · DI-02 made Body Progress keep EVERY photo shown
// when a re-sign after a return (PS-I4-14, back >= 50 minutes later) failed
// in any part, even for one path, or when only the gallery request failed
// while the baselines signed. The fresh URLs were all thrown away, and the
// kept ones had already expired, so any photo not in the image cache drew
// "Couldn't open" until a pull-to-refresh or the next return.
//
// Now a re-sign's answer is taken row by row (a baseline side, a gallery
// photo):
// - a row that signed shows its fresh URL;
// - a row that is gone shows that, as before;
// - a row whose signing failed (on its own, or because its request failed)
//   keeps what is shown for it;
// - the signing time moves only when every row signed, so the next return
//   tries again.
// The failure is recorded, as before. When everything fails, nothing changes
// (FIX4 · DI-02, unchanged), and a first load that fails still says so.
// Nothing new is said.
//
// Harness: m25_fix4_di02_progress_resign_failure_keeps_photos_test's, with a
// wrapper that gives each sign request's URLs their own token (`?token=rN`,
// N = that request's number), so a URL signed again is told apart from the
// one shown, and that can fail the gallery's or the baselines' request
// alone. MOCKED.
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission25/impl/FIX4b/before/ (logs/F3_before.log).

const _photosFailed = "Couldn't load some of your photos";

class _Server extends MemberSwitchServer {
  /// Sign requests answered so far (the token of the latest).
  var round = 0;
  bool failGallery = false;
  bool failBaselines = false;

  @override
  void reset() {
    super.reset();
    round = 0;
    failGallery = failBaselines = false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final answer = await super.send(request);
    if (request.method != 'POST' ||
        request.url.path != '/storage/v1/object/sign/progress-photos' ||
        request is! http.Request) {
      return answer;
    }
    final body = await answer.stream.bytesToString();
    final paths =
        ((jsonDecode(request.body) as Map)['paths'] as List).cast<String>();
    final gallery = paths.any((p) => p.contains('gallery_'));
    if (gallery ? failGallery : failBaselines) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(
              jsonEncode({'message': 'refused SECRET', 'code': 'XX000'}))),
          500,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    round++;
    return http.StreamedResponse(
        Stream.value(
            utf8.encode(body.replaceAll('?token=t', '?token=r$round'))),
        answer.statusCode,
        request: request,
        headers: answer.headers);
  }
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];
  var now = DateTime(2026, 12, 10, 9);

  Map<String, Object?> galleryLog(int i) => {
        'id': 'p$i',
        'storage_path': '$memberA/gallery_$i.jpg',
        'side': 'front',
        'logged_at': '2026-12-0${i}T08:00:00Z',
      };

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
    now = DateTime(2026, 12, 10, 9);
    localDayClock = () => now;
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'weight_kg': 80.0, 'weight_goal_kg': 75.0}
        ],
      },
      'weight_logs': {memberA: []},
      'body_measurements': {memberA: []},
      'progress_photo_logs': {
        memberA: [galleryLog(2), galleryLog(1)],
      },
    });
    server.objects
      ..add('$memberA/front.jpg')
      ..add('$memberA/gallery_1.jpg')
      ..add('$memberA/gallery_2.jpg');
  });
  tearDown(() {
    localDayClock = DateTime.now;
    resetFailureSink();
  });

  Future<void> settle(WidgetTester t, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openPhotos(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(home: ProgressScreen(initialTab: 2))));
    await settle(t);
  }

  /// Away and back: the app is hidden, then resumed [after] later.
  Future<void> awayFor(WidgetTester t, Duration after) async {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await t.pump();
    now = now.add(after);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    // supabase_flutter restarts gotrue's auto-refresh ticker on resume;
    // inside the fake clock it would outlive the test.
    Supabase.instance.client.auth.stopAutoRefresh();
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  int signs() => server.seen.where((r) => r.target.startsWith('sign/')).length;

  /// The tokens of the URLs drawn for [file] (`front.jpg`, `gallery_1.jpg`).
  Set<String> tokens(WidgetTester t, String file) => {
        for (final i in t.widgetList<Image>(find.byType(Image)))
          if (i.image case NetworkImage(:final url))
            if (url.contains('$memberA/$file?'))
              Uri.parse(url).queryParameters['token']!
      };

  /// The first load: the baselines are request 1, the gallery request 2.
  Future<void> loaded(WidgetTester t) async {
    await openPhotos(t);
    expect(tokens(t, 'front.jpg'), {'r1'}, reason: 'premise');
    expect(tokens(t, 'gallery_1.jpg'), {'r2'}, reason: 'premise');
    expect(tokens(t, 'gallery_2.jpg'), {'r2'}, reason: 'premise');
    expect(find.text(_photosFailed), findsNothing, reason: 'premise');
  }

  /// The signing time did not move: the next return (10 minutes on) signs
  /// again; once that lands in full, the one after does not.
  Future<void> expectRetriedOnNextReturn(WidgetTester t) async {
    server.unsignable.clear();
    server.failGallery = server.failBaselines = false;
    final before = signs();
    await awayFor(t, const Duration(minutes: 10));
    expect(signs(), greaterThan(before),
        reason: 'the failed re-sign\'s time is not the signing time: the '
            'next return tries again');
    // The baselines' request, then the gallery's: the last two.
    expect(tokens(t, 'front.jpg'), {'r${server.round - 1}'},
        reason: 'signed again, and shown');
    expect(tokens(t, 'gallery_1.jpg'), {'r${server.round}'});
    expect(tokens(t, 'gallery_2.jpg'), {'r${server.round}'});
    final landed = signs();
    await awayFor(t, const Duration(minutes: 10));
    expect(signs(), landed, reason: 'landed in full: no loop');
  }

  testWidgets(
      'all OK: every photo shows its fresh URL, and that is the signing time',
      (t) async {
    await loaded(t);
    await awayFor(t, const Duration(minutes: 70));
    expect(tokens(t, 'front.jpg'), {'r3'});
    expect(tokens(t, 'gallery_1.jpg'), {'r4'});
    expect(tokens(t, 'gallery_2.jpg'), {'r4'});
    expect(find.text(_photosFailed), findsNothing);
    expect(reported, isEmpty);
    final landed = signs();
    await awayFor(t, const Duration(minutes: 10));
    expect(signs(), landed, reason: 'signed 10 minutes ago: not again');
    await close(t);
  });

  testWidgets(
      'THE defect: one gallery path fails at the re-sign — the photos that '
      'signed show their fresh URL; only the failed one keeps its URL',
      (t) async {
    await loaded(t);
    server.unsignable.add('$memberA/gallery_1.jpg');
    await awayFor(t, const Duration(minutes: 70));
    expect(tokens(t, 'front.jpg'), {'r3'},
        reason: 'THE defect: the baseline signed again, and its fresh URL '
            'was thrown away for the expired one');
    expect(tokens(t, 'gallery_2.jpg'), {'r4'},
        reason: 'THE defect: this photo signed again, and its fresh URL was '
            'thrown away');
    expect(tokens(t, 'gallery_1.jpg'), {'r2'},
        reason: 'the failed photo keeps the URL shown for it');
    expect(find.text(_photosFailed), findsNothing,
        reason: 'a shown photo is not called unopened by a failed re-sign');
    expect(reported.map((f) => f.origin), contains('ProgressScreen.openPhoto'),
        reason: 'the failure is still recorded');
    expect(find.textContaining('SECRET'), findsNothing);
    await expectRetriedOnNextReturn(t);
    await close(t);
  });

  testWidgets(
      'one baseline path fails at the re-sign — it keeps its URL; the '
      'gallery shows its fresh URLs', (t) async {
    await loaded(t);
    server.unsignable.add('$memberA/front.jpg');
    await awayFor(t, const Duration(minutes: 70));
    expect(tokens(t, 'front.jpg'), {'r1'}, reason: 'kept');
    expect(tokens(t, 'gallery_1.jpg'), {'r4'},
        reason: 'THE defect: thrown away');
    expect(tokens(t, 'gallery_2.jpg'), {'r4'},
        reason: 'THE defect: thrown away');
    expect(find.text(_photosFailed), findsNothing);
    expect(reported.map((f) => f.origin), contains('ProgressScreen.openPhoto'));
    await expectRetriedOnNextReturn(t);
    await close(t);
  });

  testWidgets(
      'THE defect: only the gallery request fails — the baselines show their '
      'fresh URLs; the gallery photos keep theirs', (t) async {
    await loaded(t);
    server.failGallery = true;
    await awayFor(t, const Duration(minutes: 70));
    expect(tokens(t, 'front.jpg'), {'r3'},
        reason: 'THE defect: the baselines signed, and their fresh URLs were '
            'thrown away');
    expect(tokens(t, 'gallery_1.jpg'), {'r2'}, reason: 'kept');
    expect(tokens(t, 'gallery_2.jpg'), {'r2'}, reason: 'kept');
    expect(find.text(_photosFailed), findsNothing);
    expect(reported.map((f) => f.origin), contains('ProgressScreen.openPhoto'));
    expect(find.textContaining('SECRET'), findsNothing);
    await expectRetriedOnNextReturn(t);
    await close(t);
  });

  // M25 · TIDY3 (REVIEW_FIX4b R-4): the mirror of the case above.
  testWidgets(
      'only the baselines\' request fails — the gallery shows its fresh '
      'URLs; the baselines keep theirs', (t) async {
    await loaded(t);
    server.failBaselines = true;
    await awayFor(t, const Duration(minutes: 70));
    expect(tokens(t, 'front.jpg'), {'r1'}, reason: 'kept');
    expect(tokens(t, 'gallery_1.jpg'), {'r3'},
        reason: 'THE defect: the gallery signed, and its fresh URLs were '
            'thrown away');
    expect(tokens(t, 'gallery_2.jpg'), {'r3'},
        reason: 'THE defect: thrown away');
    expect(find.text(_photosFailed), findsNothing);
    expect(reported.map((f) => f.origin), contains('ProgressScreen.openPhoto'));
    expect(find.textContaining('SECRET'), findsNothing);
    await expectRetriedOnNextReturn(t);
    await close(t);
  });

  testWidgets(
      'all failed: everything shown stays as it was (FIX4 · DI-02, '
      'unchanged), and the next return tries again', (t) async {
    await loaded(t);
    server
      ..failGallery = true
      ..failBaselines = true;
    final before = signs();
    await awayFor(t, const Duration(minutes: 70));
    expect(signs(), greaterThan(before), reason: 'premise: signed again');
    expect(tokens(t, 'front.jpg'), {'r1'});
    expect(tokens(t, 'gallery_1.jpg'), {'r2'});
    expect(tokens(t, 'gallery_2.jpg'), {'r2'});
    expect(find.text(_photosFailed), findsNothing);
    expect(reported.map((f) => f.origin), contains('ProgressScreen.openPhoto'));
    await expectRetriedOnNextReturn(t);
    await close(t);
  });

  testWidgets(
      'a photo that could not be opened at the load and fails again stays '
      '"could not be opened"; one that signs now shows', (t) async {
    server.unsignable.add('$memberA/gallery_1.jpg');
    await openPhotos(t);
    expect(find.text(_photosFailed), findsOneWidget, reason: 'premise');
    expect(tokens(t, 'gallery_1.jpg'), isEmpty, reason: 'premise');
    await awayFor(t, const Duration(minutes: 70));
    expect(tokens(t, 'gallery_1.jpg'), isEmpty);
    expect(find.text(_photosFailed), findsOneWidget,
        reason: 'still not opened: still said, as shown');
    expect(tokens(t, 'gallery_2.jpg'), {'r4'},
        reason: 'THE defect: thrown away');
    expect(tokens(t, 'front.jpg'), {'r3'}, reason: 'THE defect: thrown away');
    server.unsignable.clear();
    await awayFor(t, const Duration(minutes: 10));
    expect(tokens(t, 'gallery_1.jpg'), {'r6'},
        reason: 'the next return tried again, and it signed');
    expect(find.text(_photosFailed), findsNothing);
    await close(t);
  });

  testWidgets(
      'a re-sign that finds a gallery file gone (not a failure) while '
      'another fails shows that one gone, as a load would', (t) async {
    await loaded(t);
    server.objects.remove('$memberA/gallery_2.jpg');
    server.unsignable.add('$memberA/gallery_1.jpg');
    await awayFor(t, const Duration(minutes: 70));
    expect(tokens(t, 'gallery_2.jpg'), isEmpty,
        reason: 'the re-sign\'s answer is taken: that photo is gone');
    expect(find.text(progressPhotoMissingMessage), findsOneWidget,
        reason: 'THE defect: the whole answer was thrown away');
    expect(tokens(t, 'gallery_1.jpg'), {'r2'}, reason: 'kept');
    expect(tokens(t, 'front.jpg'), {'r3'});
    await close(t);
  });

  testWidgets(
      'control: a photo shown as gone at the load whose re-sign fails stays '
      'shown as gone (what is shown for it is kept)', (t) async {
    server.objects.remove('$memberA/gallery_2.jpg');
    await openPhotos(t);
    expect(find.text(progressPhotoMissingMessage), findsOneWidget,
        reason: 'premise');
    server.unsignable.add('$memberA/gallery_2.jpg');
    await awayFor(t, const Duration(minutes: 70));
    expect(find.text(progressPhotoMissingMessage), findsOneWidget,
        reason: 'kept: still gone, not a new state');
    expect(find.text(_photosFailed), findsNothing);
    await close(t);
  });
}
