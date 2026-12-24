import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/member_switch_server.dart';

// Mission 25 · W4 · REVIEW_W2b R1: Body Progress re-signs its photos when the
// app comes back after 50 minutes or more (M25 · PS-I4-14), and drops the
// re-sign's answer when a load replaced the photo list meanwhile (W2b A). That
// is right when the load signed AFTER the resume. But a load can be in flight
// across the background INSIDE its signing: its sign request went out before
// the app was suspended, and the answer is delivered at the resume. Its URLs
// were then signed 70 minutes earlier, the re-sign's fresh answer was
// dropped, and nothing signed again until the next resume or reload: photos
// not in the image cache failed to open.
//
// Now a dropped re-sign is followed by one more check (`_resignPhotosIfOld`
// again, once the re-sign is released): it compares the age of the newer
// load's signing, and signs the list on screen only if that is old too. A
// load that signed after the resume is fresh, so nothing more is asked: it
// does not loop. Nothing new is said or drawn.
//
// The fake: MemberSwitchServer; `holds` keeps a request's answer back (the
// hold is taken when the request arrives). MOCKED.
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission25/impl/W4/before/ (logs/R1_before.log).

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];
  var now = DateTime(2026, 12, 10, 9);
  const signKey = 'POST sign/progress-photos:$memberA';
  const photoLogsKey = 'GET progress_photo_logs:$memberA';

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
        memberA: [galleryLog(1)],
      },
    });
    server.objects
      ..add('$memberA/front.jpg')
      ..add('$memberA/gallery_1.jpg');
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

  List<SeenRequest> signs() => [
        for (final r in server.seen)
          if (r.target.startsWith('sign/')) r
      ];

  List<String> pathsOf(SeenRequest r) =>
      ((r.body as Map)['paths'] as List).cast<String>();

  bool isGallerySign(SeenRequest r) =>
      pathsOf(r).any((p) => p.contains('gallery_'));

  /// The photo URLs drawn.
  List<String> shown(WidgetTester t) => t
      .widgetList<Image>(find.byType(Image))
      .map((i) => i.image)
      .whereType<NetworkImage>()
      .map((i) => i.url)
      .toList();

  bool showsGallery(WidgetTester t, int i) =>
      shown(t).any((u) => u.contains('gallery_$i.jpg?'));

  /// The front photo cannot be opened, so "Try again" is offered; a newer
  /// photo is logged meanwhile, which the next load brings.
  Future<void> openWithTryAgain(WidgetTester t) async {
    server.unsignable.add('$memberA/front.jpg');
    await openPhotos(t);
    expect(find.text('Try again'), findsOneWidget, reason: 'premise');
    expect(showsGallery(t, 1), isTrue, reason: 'premise');
    server.unsignable.clear();
    server.rows['progress_photo_logs']![memberA]!.insert(0, galleryLog(2));
    server.objects.add('$memberA/gallery_2.jpg');
  }

  testWidgets(
      'THE defect: the load\'s own signing was out across the background (its '
      'answer arrives at the resume); the re-sign is dropped, and the photos '
      'on screen are signed again', (t) async {
    await openWithTryAgain(t);

    // Try again at 9:00: the load's first sign request goes out and is held
    // (the app is suspended with it in flight).
    final loadSign = Completer<void>();
    server.holds[signKey] = loadSign;
    await t.tap(find.text('Try again'));
    await settle(t);

    // Back after 70 minutes: the re-sign (of the list on screen, gallery_1)
    // goes out and is held too.
    final resign = Completer<void>();
    server.holds[signKey] = resign;
    final atResume = signs().length;
    await awayFor(t, const Duration(minutes: 70));
    expect(signs().length, atResume + 1,
        reason: 'premise: the re-sign went out while the load was in flight');
    server.holds.remove(signKey);

    // The load's answer arrives (signed at 9:00) and shows the newer list.
    loadSign.complete();
    await settle(t);
    expect(showsGallery(t, 2), isTrue,
        reason: 'premise: the load drew the newest photo');

    // Then the re-sign answers: its list is no longer the one on screen, so
    // its answer is dropped (W2b A).
    final beforeRelease = signs().length;
    final reportedBefore = reported.length;
    resign.complete();
    await settle(t);
    final after = signs().skip(beforeRelease).toList();
    expect(after, isNotEmpty, reason: 'premise: the re-sign went on');
    expect(isGallerySign(after.first), isTrue,
        reason: 'premise: the re-sign\'s own gallery sign');
    expect(pathsOf(after.first), isNot(contains('$memberA/gallery_2.jpg')),
        reason: 'premise: the re-sign signed the older photo list');

    expect(after, hasLength(3),
        reason: 'THE defect: once the re-sign was dropped, nothing signed the '
            'newer list again, although it was signed 70 minutes ago: '
            '${after.map(pathsOf).toList()}');
    expect(isGallerySign(after.last), isTrue);
    expect(pathsOf(after.last),
        containsAll(['$memberA/gallery_1.jpg', '$memberA/gallery_2.jpg']),
        reason: 'the list on screen now is the one signed again');
    expect(showsGallery(t, 2), isTrue);
    expect(showsGallery(t, 1), isTrue);
    expect(find.text("Couldn't load some of your photos"), findsNothing);
    expect(reported.skip(reportedBefore), isEmpty,
        reason: 'nothing failed after the release (the front photo\'s '
            'refusal at the first open is the premise)');

    // And it stops there: no loop.
    await settle(t);
    expect(signs().length, beforeRelease + 3);
    await close(t);
  });

  testWidgets(
      'control (no loop): the load signs AFTER the resume — the re-sign is '
      'dropped and nothing more is asked', (t) async {
    await openWithTryAgain(t);

    // Try again: the load is held on its photo-log read, before any signing.
    final loadRead = Completer<void>();
    server.holds[photoLogsKey] = loadRead;
    await t.tap(find.text('Try again'));
    await settle(t);
    server.holds.remove(photoLogsKey);

    final resign = Completer<void>();
    server.holds[signKey] = resign;
    final atResume = signs().length;
    await awayFor(t, const Duration(minutes: 70));
    expect(signs().length, atResume + 1,
        reason: 'premise: the re-sign went out while the load was in flight');
    server.holds.remove(signKey);

    // The load goes on now (10:10): its signing is fresh.
    loadRead.complete();
    await settle(t);
    expect(showsGallery(t, 2), isTrue,
        reason: 'premise: the load drew the newest photo');

    final beforeRelease = signs().length;
    resign.complete();
    await settle(t);
    await settle(t);
    final after = signs().skip(beforeRelease).toList();
    expect(after, hasLength(1),
        reason: 'only the re-sign\'s own gallery sign; the newer load signed '
            'after the resume, so nothing is signed again: '
            '${after.map(pathsOf).toList()}');
    expect(pathsOf(after.single), isNot(contains('$memberA/gallery_2.jpg')),
        reason: 'premise: that is the re-sign of the older list');
    expect(showsGallery(t, 2), isTrue);
    expect(showsGallery(t, 1), isTrue);
    await close(t);
  });
}
