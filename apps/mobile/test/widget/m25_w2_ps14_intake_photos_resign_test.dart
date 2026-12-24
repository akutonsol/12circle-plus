import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/member_switch_server.dart';

// Mission 25 · W2 · PS-I4-14, the intake_flow_screen.dart part
// (item4/REVIEW_I4_PAGINATION_STORAGE.md §1 I4-14).
//
// The intake's Progress Photos step finds the stored baseline photos by
// signing each candidate path for 3600 s, and held the URLs it found for the
// step's life. Left in the background for more than an hour and brought
// back, a photo not already in the image cache failed to load.
//
// Now the time of that look is kept, and when the app comes back to the
// foreground ≥ 50 minutes later (or with the clock set back before it), the
// step looks again, exactly as it does when it opens (the same probe, the
// same rules), as the chat does for its photos (M23 · D-09). Nothing new is
// said.
//
// Time comes from `localNow()` (`localDayClock`, the app's clock seam).
// HOW TO SEE IT FAIL: intake_flow_screen.dart from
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

const _photosPage = 21; // the intake's Progress Photos step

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
          {
            'id': memberA,
            'onboarding_step': _photosPage,
            'weight_kg': 80.0,
            'weight_goal_kg': 75.0,
          }
        ],
      },
    });
    server.objects.add('$memberA/front.jpg');
  });
  tearDown(() {
    localDayClock = DateTime.now;
    resetFailureSink();
  });

  Future<void> settle(WidgetTester t, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(430, 1600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: IntakeFlowScreen())));
    await settle(t);
    expect(find.text('Continue (1/3)'), findsOneWidget,
        reason: 'premise: the stored Front was found');
  }

  Future<void> awayFor(WidgetTester t, Duration after) async {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await t.pump();
    now = now.add(after);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    Supabase.instance.client.auth.stopAutoRefresh();
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  /// The URLs of the Front photo as shown.
  List<String> frontUrls(WidgetTester t) => [
        for (final i in t.widgetList<Image>(find.byType(Image)))
          if (i.image case NetworkImage(:final url))
            if (url.contains('front.jpg')) url
      ];

  List<SeenRequest> frontSigns() => [
        for (final r in server.seen)
          if (r.target == 'sign/progress-photos/$memberA/front.jpg') r
      ];

  testWidgets(
      'THE defect: back after 70 minutes — the stored photo is signed again',
      (t) async {
    await open(t);
    expect(frontSigns(), hasLength(1), reason: 'premise: found on opening');
    final before = frontUrls(t);
    expect(before, hasLength(1), reason: 'premise: the Front photo is shown');
    await awayFor(t, const Duration(minutes: 70));
    expect(frontSigns(), hasLength(2),
        reason: 'THE defect: the URL signed 70 minutes ago (it lives 60) was '
            'kept');
    // M25 · FIX6 · M25-FIN-11(b): and the fresh URL is the one shown.
    expect(frontUrls(t), hasLength(1));
    expect(frontUrls(t).single, isNot(before.single),
        reason: 'the stale URL is still the one shown');
    expect(frontSigns().every((r) => r.who == memberA), isTrue);
    expect(find.text('Continue (1/3)'), findsOneWidget,
        reason: 'the step is as it was');
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets('CONTROL: back after 10 minutes — nothing is signed again',
      (t) async {
    await open(t);
    await awayFor(t, const Duration(minutes: 10));
    expect(frontSigns(), hasLength(1));
    await close(t);
  });

  testWidgets(
      'the clock was set back while away: signed again (the age is unknown)',
      (t) async {
    await open(t);
    await awayFor(t, const Duration(minutes: -30));
    expect(frontSigns(), hasLength(2));
    await close(t);
  });
}
