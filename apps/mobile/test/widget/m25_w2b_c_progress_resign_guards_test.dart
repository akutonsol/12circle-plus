import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/member_switch_server.dart';

// Mission 25 · W2b · C (REVIEW_W2 F6): the guards of Body Progress's photo
// re-sign on resume (M25 · PS-I4-14, `_resignPhotosIfOld`), which no test
// exercised:
//   * a member change while the re-sign is out: it goes stale — nothing
//     more is signed for the member who left (as the next one), and nothing
//     of theirs is shown;
//   * a resume at the very instant of a member change, before the screen
//     has heard it: nothing is signed for the member who left;
//   * `_resigning`: a second resume while one re-sign is out does not start
//     another; once it is done, the next resume re-signs as before.
// These pin behaviour already in the code (they pass on BASE); the mutants
// in impl/W2b/logs/mut_C_* show that each guard is what they pin.
//
// The fake: MemberSwitchServer; `holds` keeps a request's answer back (the
// hold is taken when the request arrives); `switchAnd` acts the instant the
// auth client says the member changed. MOCKED.

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];
  var now = DateTime(2026, 12, 10, 9);
  const signKeyA = 'POST sign/progress-photos:$memberA';

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
    watchAuthChanges();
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

  void background(WidgetTester t) {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
  }

  void foreground(WidgetTester t) {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }

  /// Away and back: the app is hidden, then resumed [after] later.
  Future<void> awayFor(WidgetTester t, Duration after) async {
    background(t);
    await t.pump();
    now = now.add(after);
    foreground(t);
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

  /// The storage paths a sign request names.
  List<String> pathsOf(SeenRequest r) => r.target == 'sign/progress-photos'
      ? ((r.body as Map)['paths'] as List).cast<String>()
      : [r.target.substring('sign/progress-photos/'.length)];

  /// Sign requests from [from] on that name one of member A's photos.
  List<SeenRequest> signsOfA(int from) => [
        for (final r in signs().skip(from))
          if (pathsOf(r).any((p) => p.startsWith('$memberA/'))) r
      ];

  List<String> shown(WidgetTester t) => t
      .widgetList<Image>(find.byType(Image))
      .map((i) => i.image)
      .whereType<NetworkImage>()
      .map((i) => i.url)
      .toList();

  group('a member change', () {
    for (final (what, toB) in [
      ('member B signs in', true),
      ('the member signs out', false),
    ]) {
      testWidgets(
          '$what while the re-sign is out: nothing more is signed for A, '
          'and nothing of A\'s is shown', (t) async {
        await openPhotos(t);
        expect(shown(t).where((u) => u.contains(memberA)), isNotEmpty,
            reason: "premise: A's photos are shown");
        final hold = Completer<void>();
        server.holds[signKeyA] = hold;
        final before = signs().length;
        await awayFor(t, const Duration(minutes: 70));
        expect(signs().length, before + 1,
            reason: "premise: the re-sign's first request is out, held");
        server.holds.remove(signKeyA);

        await t.runAsync(() => toB ? signInAs(memberB) : signOut());
        await settle(t);
        final atChange = signs().length;
        hold.complete();
        await settle(t);

        expect(signsOfA(atChange), isEmpty,
            reason: "the re-sign went on to sign A's gallery photo after A "
                'had left (as ${toB ? 'B' : 'nobody'})');
        expect(shown(t).where((u) => u.contains(memberA)), isEmpty,
            reason: "A's photos were shown after A had left");
        await close(t);
      });
    }

    testWidgets(
        'resumed at the very instant B signs in, before the screen has heard '
        'it: nothing is signed for A', (t) async {
      await openPhotos(t);
      final before = signs().length;
      background(t);
      await t.pump();
      now = now.add(const Duration(minutes: 70));
      await t.runAsync(() => switchAnd(memberB, () => foreground(t)));
      Supabase.instance.client.auth.stopAutoRefresh();
      await settle(t);
      expect(signsOfA(before), isEmpty,
          reason: "a re-sign of A's photos went out after A had left");
      expect(shown(t).where((u) => u.contains(memberA)), isEmpty);
      await close(t);
    });
  });

  group('one re-sign at a time (`_resigning`)', () {
    testWidgets('a second resume while a re-sign is out does not start another',
        (t) async {
      await openPhotos(t);
      final hold = Completer<void>();
      server.holds[signKeyA] = hold;
      final before = signs().length;
      await awayFor(t, const Duration(minutes: 70));
      expect(signs().length, before + 1, reason: 'premise: one is out');
      await awayFor(t, const Duration(minutes: 5));
      expect(signs().length, before + 1,
          reason: 'a second re-sign was started beside the first');
      server.holds.remove(signKeyA);
      hold.complete();
      await settle(t);
      expect(find.text("Couldn't load some of your photos"), findsNothing);
      await close(t);
    });

    testWidgets(
        'control: once that re-sign is done, the next resume 50 minutes on '
        're-signs again', (t) async {
      await openPhotos(t);
      await awayFor(t, const Duration(minutes: 70));
      final after1 = signs().length;
      await awayFor(t, const Duration(minutes: 55));
      expect(signs().length, greaterThan(after1),
          reason: 'the guard was never released');
      await close(t);
    });
  });
}
