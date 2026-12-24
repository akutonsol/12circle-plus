import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/member_switch_server.dart';

// Mission 25 · FIX4 · M25-DI-02 (item4 REVIEW_ITEM4_DATA_INTEGRITY): W2's
// PS-I4-14 re-sign on Body Progress (back in the foreground >= 50 minutes
// after the photos were signed) took a FAILED re-sign's answer as the new
// state of the photos.
//
// One failed request (a network blip just after the resume is common) made
// every photo "unopened": URLs that were still showing were replaced by
// "Couldn't load some of your photos". And the failed attempt's time became
// the photos' signing time, so the next return within 50 minutes did not try
// again; only Try again or a reload did. BASE (no re-sign) kept showing them,
// and W45b B1 chose the same for the coach's client page: a failed return
// re-read keeps the page.
//
// Now a re-sign with any failure keeps what is shown and leaves the signing
// time as it was (so the next return tries again); the failure is recorded,
// as before. A first load that fails is unchanged ("Couldn't load some of
// your photos", with Try again). Nothing new is said.
//
// Harness: m25_w2_ps14_progress_photos_resign_test's. MOCKED.
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission25/impl/FIX4/before/ (logs/DI-02_before.log).

const _photosFailed = "Couldn't load some of your photos";

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];
  var now = DateTime(2026, 12, 10, 9);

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
        memberA: [
          {
            'id': 'p1',
            'storage_path': '$memberA/gallery_1.jpg',
            'side': 'front',
            'logged_at': '2026-12-09T08:00:00Z',
          },
        ],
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

  int signs() => server.seen.where((r) => r.target.startsWith('sign/')).length;

  /// The photo URLs the screen draws.
  List<String> shown(WidgetTester t) => [
        for (final i in t.widgetList<Image>(find.byType(Image)))
          if (i.image case NetworkImage(:final url)) url
      ];

  void expectBothShown(WidgetTester t, String why) {
    final urls = shown(t);
    expect(urls.where((u) => u.contains('$memberA/gallery_1.jpg')), isNotEmpty,
        reason: 'the gallery photo: $why');
    expect(urls.where((u) => u.contains('$memberA/front.jpg')), isNotEmpty,
        reason: 'the front baseline: $why');
  }

  testWidgets(
      'THE defect: back after 70 minutes, the re-sign request fails — the '
      'photos stay as they were; recorded, nothing new said', (t) async {
    await openPhotos(t);
    expectBothShown(t, 'premise: shown after the load');
    expect(find.text(_photosFailed), findsNothing, reason: 'premise');
    final before = signs();
    server.fails.add('POST sign/progress-photos:$memberA');
    await awayFor(t, const Duration(minutes: 70));
    expect(signs(), greaterThan(before), reason: 'premise: signed again');
    expect(find.text(_photosFailed), findsNothing,
        reason: 'THE defect: a failed re-sign replaced photos that were '
            'showing with "Couldn\'t load some of your photos"');
    expectBothShown(t, 'THE defect: kept, as BASE kept them');
    expect(reported.map((f) => f.origin), contains('ProgressScreen.openPhoto'),
        reason: 'the failure is still recorded');
    expect(find.textContaining('SECRET'), findsNothing);
    await close(t);
  });

  testWidgets(
      'THE defect: the failed attempt is not the signing time — the next '
      'return (10 minutes later) tries again, and it lands', (t) async {
    await openPhotos(t);
    server.fails.add('POST sign/progress-photos:$memberA');
    await awayFor(t, const Duration(minutes: 70));
    final afterFailure = signs();
    server.fails.clear();
    await awayFor(t, const Duration(minutes: 10));
    expect(signs(), greaterThan(afterFailure),
        reason: 'THE defect: the failed re-sign\'s time became the photos\' '
            'signing time, so nothing was signed again for 50 minutes');
    expectBothShown(t, 'signed again');
    final landed = signs();
    await awayFor(t, const Duration(minutes: 10));
    expect(signs(), landed,
        reason: 'once a re-sign lands, its time is the signing time again '
            '(no loop)');
    await close(t);
  });

  testWidgets(
      'one photo refused on its own at the re-sign: the photos on screen are '
      'kept too', (t) async {
    await openPhotos(t);
    server.unsignable.add('$memberA/gallery_1.jpg');
    await awayFor(t, const Duration(minutes: 70));
    expect(find.text(_photosFailed), findsNothing);
    expectBothShown(t, 'kept');
    expect(reported.map((f) => f.origin), contains('ProgressScreen.openPhoto'));
    await close(t);
  });

  testWidgets(
      'control: a first load whose signing fails still says "Couldn\'t load '
      'some of your photos", as before', (t) async {
    server.fails.add('POST sign/progress-photos:$memberA');
    await openPhotos(t);
    expect(find.text(_photosFailed), findsOneWidget);
    expect(shown(t), isEmpty, reason: 'nothing was signed');
    await close(t);
  });

  testWidgets(
      'control: a re-sign that finds the gallery file gone (not a failure) '
      'shows that, as a load would', (t) async {
    await openPhotos(t);
    server.objects.remove('$memberA/gallery_1.jpg');
    await awayFor(t, const Duration(minutes: 70));
    expect(find.text(_photosFailed), findsNothing);
    expect(shown(t).where((u) => u.contains('$memberA/gallery_1.jpg')), isEmpty,
        reason: 'the re-sign\'s answer is taken: that photo is gone');
    expect(shown(t).where((u) => u.contains('$memberA/front.jpg')), isNotEmpty);
    await close(t);
  });
}
