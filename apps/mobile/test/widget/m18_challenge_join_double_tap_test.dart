import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/features/challenges/data/live_challenge_service.dart';
import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:circle_fitness/features/challenges/presentation/challenge_detail_screen.dart';
import 'package:circle_fitness/features/challenges/presentation/widgets/challenge_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 18 · review_post PT-8 (of MC-3).
//
// MC-3 gave `ChallengeNotifier.joinChallenge` an in-flight guard: a second
// tap while a join is being sent is ignored and answers `null` (not `false`,
// which is a failed join). Each caller returns on `null`. Nothing tested a
// caller: one that took `null` as a failure would say "Unable to join —
// please try again." on a double tap, while the first join went on to work.
//
// Harness: challenge_join_reports_outcome_test.dart's (the detail screen on a
// router, the notifier over a fake service), the service's join held open.
// MOCKED. HOW TO SEE IT FAIL: failfirst/m18_post_pt8_mutant_null_as_failure.log
// (the detail screen taking `null` as `false`).

class _HeldJoin extends LiveChallengeService {
  final release = Completer<void>();
  int joins = 0;
  @override
  Future<void> joinChallenge(String challengeId) async {
    joins++;
    await release.future;
  }
}

class _MemoryStore extends GotrueAsyncStorage {
  final Map<String, String> _m = {};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

class _Offline extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(Stream.value(utf8.encode('[]')), 200,
          request: request, headers: {'content-type': 'application/json'});
}

final _challenge = Challenge(
    id: 'ch-1',
    title: 'Ten K Steps',
    description: 'Walk',
    type: ChallengeType.steps,
    status: ChallengeStatus.active,
    startDate: DateTime(2026, 11, 1),
    endDate: DateTime(2026, 12, 1),
    targetValue: 10000,
    unit: 'steps',
    myProgress: 0,
    participantCount: 3,
    leaderboard: const [],
    rewards: const [],
    badges: const [],
    isJoined: false,
    coachName: 'Coach',
    emoji: '👟');

Future<void> _frames(WidgetTester t, int n) async {
  for (var i = 0; i < n; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _Offline(),
      authOptions: FlutterAuthClientOptions(
          localStorage: const EmptyLocalStorage(),
          pkceAsyncStorage: _MemoryStore(),
          detectSessionInUri: false),
      debug: false,
    );
  });

  testWidgets(
      'a second tap on Join Challenge while the first is sent says nothing, '
      'and the first join closes the screen', (t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    final svc = _HeldJoin();
    final router = GoRouter(initialLocation: '/', routes: [
      GoRoute(
          path: '/',
          builder: (_, __) => const Scaffold(body: Text('Challenges list')),
          routes: [
            GoRoute(
                path: 'detail',
                builder: (_, __) => const ChallengeDetailScreen())
          ]),
    ]);
    await t.pumpWidget(ProviderScope(
      overrides: [
        selectedChallengeProvider.overrideWith((ref) => _challenge),
        challengeNotifierProvider
            .overrideWith((ref) => ChallengeNotifier([_challenge], svc)),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    router.push('/detail');
    await _frames(t, 20);
    await t.tap(find.text('Join Challenge'));
    await _frames(t, 2);
    await t.tap(find.text('Join Challenge'));
    await _frames(t, 5);
    expect(svc.joins, 1, reason: 'premise: one join sent (MC-3)');
    expect(find.text('Unable to join — please try again.'), findsNothing,
        reason: 'the ignored tap is not a failed join');
    svc.release.complete();
    await _frames(t, 10);
    expect(find.text('Challenges list'), findsOneWidget,
        reason: 'the first join worked and closed the screen');
    expect(find.text('Unable to join — please try again.'), findsNothing);
  });

  // M18 · FT-10: the card's Join is the other caller (challenge_card.dart's
  // `if (ok == null) return;`).
  testWidgets(
      'a second tap on a card\'s Join while the first is sent says nothing',
      (t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 1200);
    addTearDown(t.view.reset);
    final svc = _HeldJoin();
    await t.pumpWidget(ProviderScope(
      overrides: [
        challengeNotifierProvider
            .overrideWith((ref) => ChallengeNotifier([_challenge], svc)),
      ],
      child: MaterialApp(
          home: Scaffold(
              body: SingleChildScrollView(
                  child: ChallengeCard(challenge: _challenge, index: 0)))),
    ));
    await _frames(t, 20);
    await t.tap(find.text('Join'));
    await _frames(t, 2);
    await t.tap(find.text('Join'), warnIfMissed: false);
    await _frames(t, 5);
    expect(svc.joins, 1, reason: 'premise: one join sent (MC-3)');
    expect(find.text('Unable to join — please try again.'), findsNothing,
        reason: 'the ignored tap is not a failed join');
    svc.release.complete();
    await _frames(t, 10);
    expect(find.text('Unable to join — please try again.'), findsNothing);
  });
}
