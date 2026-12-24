import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/member_switch_server.dart';

// Mission 25 · W2b · A (REVIEW_W2 F2): Body Progress re-signs its photos when
// the app comes back after 50 minutes or more (M25 · PS-I4-14). The re-sign
// read the load sequence without advancing it, so it went stale only for a
// load that STARTED after it. A load already in flight at the resume (Try
// again, or the reload after a photo was stored) that answered FIRST was
// then replaced by the re-sign's answer — signed for the OLD photo list: the
// newest photo lost its URL and showed the plain placeholder until the next
// load.
//
// The re-sign now keeps the photo list it signs, and shows its answer only
// if that list is still the one on screen. Nothing new is said or drawn.
//
// The fake: MemberSwitchServer; `holds` keeps a request's answer back (the
// hold is taken when the request arrives). MOCKED.
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission25/impl/W2b/before/ (logs/A_before.log).

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];
  var now = DateTime(2026, 12, 10, 9);
  const signKey = 'POST sign/progress-photos:$memberA';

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

  /// The photo URLs drawn.
  List<String> shown(WidgetTester t) => t
      .widgetList<Image>(find.byType(Image))
      .map((i) => i.image)
      .whereType<NetworkImage>()
      .map((i) => i.url)
      .toList();

  bool showsGallery(WidgetTester t, int i) =>
      shown(t).any((u) => u.contains('gallery_$i.jpg?'));

  testWidgets(
      'THE defect: a load in flight at the resume answers first, then the '
      're-sign: the newer load\'s photos stay', (t) async {
    // The front photo cannot be opened, so "Try again" is offered.
    server.unsignable.add('$memberA/front.jpg');
    await openPhotos(t);
    expect(find.text('Try again'), findsOneWidget, reason: 'premise');
    expect(showsGallery(t, 1), isTrue, reason: 'premise');

    // A newer photo was logged meanwhile; the next load brings it.
    server.unsignable.clear();
    server.rows['progress_photo_logs']![memberA]!.insert(0, galleryLog(2));
    server.objects.add('$memberA/gallery_2.jpg');

    // Try again: the load's first sign request is held.
    final loadSign = Completer<void>();
    server.holds[signKey] = loadSign;
    await t.tap(find.text('Try again'));
    await settle(t);
    final atLoad = signs().length;

    // Back after 70 minutes while that load is in flight: the re-sign (of
    // the photo list on screen, gallery_1 only) goes out and is held too.
    final resign = Completer<void>();
    server.holds[signKey] = resign;
    await awayFor(t, const Duration(minutes: 70));
    expect(signs().length, atLoad + 1,
        reason: 'premise: the re-sign went out while the load was in flight');
    server.holds.remove(signKey);

    // The load answers first, and shows the newer photo.
    loadSign.complete();
    await settle(t);
    expect(showsGallery(t, 2), isTrue,
        reason: 'premise: the load drew the newest photo');

    // Then the re-sign answers. (REVIEW_W2b R1: once dropped, it is followed
    // by a fresh re-sign of the photos on screen, so the premise is taken on
    // the held re-sign's own gallery sign: the first answered after release.)
    final answeredAtRelease = server.answered.length;
    resign.complete();
    await settle(t);
    final reSign = server.answered.skip(answeredAtRelease).firstWhere((r) =>
        r.target == 'sign/progress-photos' &&
        ((r.body as Map)['paths'] as List)
            .any((p) => '$p'.contains('gallery_')));
    expect(
        ((reSign.body as Map)['paths'] as List)
            .contains('$memberA/gallery_2.jpg'),
        isFalse,
        reason: 'premise: the re-sign signed the older photo list');

    expect(showsGallery(t, 2), isTrue,
        reason: 'THE defect: the re-sign, signed for the older photo list, '
            'replaced the newer load\'s photos; the newest photo lost its URL');
    expect(showsGallery(t, 1), isTrue);
    expect(find.text("Couldn't load some of your photos"), findsNothing);
    await close(t);
  });

  testWidgets(
      'control: no load meanwhile — the re-sign\'s answer is shown (here: a '
      'photo whose file is gone is said)', (t) async {
    // M25 · FIX4 · M25-DI-02: premise corrected. A re-sign that FAILS now
    // keeps what is shown (W45b B1's rule), so a photo that cannot be signed
    // no longer shows the re-sign's answer. The answer observed here is one
    // that is not a failure: the gallery file is gone, and that is said.
    await openPhotos(t);
    expect(find.text(progressPhotoMissingMessage), findsNothing,
        reason: 'premise');
    server.objects.remove('$memberA/gallery_1.jpg');
    final before = signs().length;
    await awayFor(t, const Duration(minutes: 70));
    expect(signs().length, greaterThan(before), reason: 'premise: re-signed');
    expect(find.text(progressPhotoMissingMessage), findsOneWidget,
        reason: "the re-sign's answer is the one on screen");
    expect(showsGallery(t, 1), isFalse);
    await close(t);
  });

  testWidgets(
      'control: the re-sign answers before the load — the load\'s answer, '
      'newest, is shown', (t) async {
    server.unsignable.add('$memberA/front.jpg');
    await openPhotos(t);
    server.unsignable.clear();
    server.rows['progress_photo_logs']![memberA]!.insert(0, galleryLog(2));
    server.objects.add('$memberA/gallery_2.jpg');

    final loadSign = Completer<void>();
    server.holds[signKey] = loadSign;
    await t.tap(find.text('Try again'));
    await settle(t);
    server.holds.remove(signKey);
    await awayFor(t, const Duration(minutes: 70));
    expect(showsGallery(t, 2), isFalse,
        reason: 'premise: the load has not answered; the re-sign has');
    loadSign.complete();
    await settle(t);
    expect(showsGallery(t, 2), isTrue);
    expect(showsGallery(t, 1), isTrue);
    expect(find.text("Couldn't load some of your photos"), findsNothing);
    await close(t);
  });
}
