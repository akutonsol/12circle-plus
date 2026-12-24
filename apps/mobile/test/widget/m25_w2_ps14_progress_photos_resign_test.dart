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

// Mission 25 · W2 · PS-I4-14, the progress_screen.dart part
// (item4/REVIEW_I4_PAGINATION_STORAGE.md §1 I4-14).
//
// Body Progress signs its photos for 3600 s and held those URLs for the
// screen's life. Left in the background for more than an hour and brought
// back, every photo not already in the image cache failed to load ("Couldn't
// open"), until the member left the screen and came back.
//
// Now the time the photos were signed is kept, and when the app comes back
// to the foreground ≥ 50 minutes later (or with the clock set back before
// it), the photos — and only the photos: nothing else is read again — are
// signed again, as the chat does for its photos (M23 · D-09,
// chat_screen.dart `_resignAfter`). The answers are taken by the same rules
// as on a load: a re-sign that fails is the existing "Couldn't load some of
// your photos" with Try again. Nothing new is said.
//
// Time comes from `localNow()` (`localDayClock`, the app's clock seam).
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission25/impl/W2/before/.

/// [MemberSwitchServer], except that every signing answers URLs of its own,
/// as Storage does (each signed URL carries a token of its own), so a fresh
/// URL replacing a stale one can be seen (M25 · FIX6 · M25-FIN-11(b): the
/// shared fake signs every request with the same URL). What is signed, and
/// whether, is unchanged.
class _FreshSigning extends MemberSwitchServer {
  var _signings = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await super.send(request);
    if (!request.url.path.startsWith('/storage/v1/object/sign/') ||
        response.statusCode != 200) {
      return response;
    }
    final n = ++_signings;
    final body = await response.stream.bytesToString();
    return http.StreamedResponse(
        Stream.value(utf8.encode(body.replaceAll('?token=t', '?token=t$n'))),
        response.statusCode,
        request: request,
        headers: response.headers);
  }
}

void main() {
  final server = _FreshSigning();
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

  /// The photo URLs as shown.
  List<String> shownUrls(WidgetTester t) => [
        for (final i in t.widgetList<Image>(find.byType(Image)))
          if (i.image case NetworkImage(:final url)) url
      ];

  List<SeenRequest> signs() => [
        for (final r in server.seen)
          if (r.target.startsWith('sign/')) r
      ];

  List<SeenRequest> reads() => [
        for (final r in server.seen)
          if (r.isRead) r
      ];

  bool signsPath(SeenRequest r, String p) =>
      r.target == 'sign/progress-photos/$p' ||
      (r.target == 'sign/progress-photos' &&
          ((r.body as Map)['paths'] as List).contains(p));

  testWidgets(
      'THE defect: back after 70 minutes — the photos are signed again; '
      'nothing else is read again', (t) async {
    await openPhotos(t);
    final signed = signs().length;
    final read = reads().length;
    expect(signed, greaterThan(0), reason: 'premise: signed on the load');
    final shown = shownUrls(t);
    expect(shown, isNotEmpty, reason: 'premise: photos are shown');

    await awayFor(t, const Duration(minutes: 70));
    final again = signs().skip(signed).toList();
    expect(again.where((r) => signsPath(r, '$memberA/front.jpg')), isNotEmpty,
        reason: 'THE defect: the baseline URL signed 70 minutes ago (it '
            'lives 60) was kept');
    expect(
        again.where((r) => signsPath(r, '$memberA/gallery_1.jpg')), isNotEmpty,
        reason: 'THE defect: so was the gallery photo\'s');
    expect(again.every((r) => r.who == memberA), isTrue);
    // M25 · FIX6 · M25-FIN-11(b): the fresh URLs are the ones shown; none
    // of the stale ones is.
    expect(shownUrls(t), hasLength(shown.length));
    expect(shownUrls(t).where(shown.contains), isEmpty,
        reason: 'a stale URL is still shown: ${shownUrls(t)}');
    // (The app bar's notifications bell reads on a resume of its own.)
    expect(
        reads()
            .skip(read)
            .map((r) => r.target)
            .where((t) => const {
                  'user_profiles',
                  'weight_logs',
                  'body_measurements',
                  'progress_photo_logs',
                }.contains(t))
            .toList(),
        isEmpty,
        reason: 'only the photos are signed again: no weights, measurements '
            'or logs are read');
    expect(find.text("Couldn't load some of your photos"), findsNothing);
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets('CONTROL: back after 10 minutes — nothing is signed again',
      (t) async {
    await openPhotos(t);
    final signed = signs().length;
    await awayFor(t, const Duration(minutes: 10));
    expect(signs().length, signed);
    await close(t);
  });

  testWidgets(
      'the device clock was set back while away: the URLs\' age is unknown, '
      'so they are signed again (as M24 · M23-MS-F3 for chat)', (t) async {
    await openPhotos(t);
    final signed = signs().length;
    await awayFor(t, const Duration(minutes: -30));
    expect(signs().length, greaterThan(signed));
    await close(t);
  });

  // M25 · FIX4 · M25-DI-02: premise corrected (lead-authorized). A re-sign
  // that fails now keeps the photos on screen and their signing time (W45b
  // B1's rule), so the next return tries again; it no longer replaces them
  // with "Couldn't load some of your photos". Still recorded. The new
  // behaviour is pinned in m25_fix4_di02_progress_resign_failure_keeps_
  // photos_test.dart; a first load that fails still says it.
  testWidgets(
      'a re-sign that fails keeps the photos shown (no "Couldn\'t load some '
      'of your photos"); recorded', (t) async {
    await openPhotos(t);
    expect(find.text("Couldn't load some of your photos"), findsNothing,
        reason: 'premise');
    final before = [
      for (final i in t.widgetList<Image>(find.byType(Image)))
        if (i.image case NetworkImage(:final url)) url
    ];
    expect(before, isNotEmpty, reason: 'premise: photos are shown');
    server.fails.add('POST sign/progress-photos:$memberA');
    await awayFor(t, const Duration(minutes: 70));
    expect(find.text("Couldn't load some of your photos"), findsNothing);
    expect([
      for (final i in t.widgetList<Image>(find.byType(Image)))
        if (i.image case NetworkImage(:final url)) url
    ], before, reason: 'the photos shown are kept');
    expect(reported.map((f) => f.origin), contains('ProgressScreen.openPhoto'));
    expect(find.textContaining('SECRET'), findsNothing);
    await close(t);
  });
}
