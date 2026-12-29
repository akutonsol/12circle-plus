import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/activity/presentation/activity_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/challenges/data/live_challenge_service.dart';
import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:circle_fitness/features/community/domain/community_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 34 · ED (security review of the fix round, F-1; sibling of EA).
//
// `ChallengeNotifier` kept ONE `lastJoinError` for every join, while its
// in-flight guard is per challenge, so joins on challenges X and Y can be out
// together. X's answer is lost (SocketException), Y is refused by the server
// (PostgrestException) and Y's failure lands before X's caller reads the
// field: Activity's SnackBar for X read Y's error and gave the refusal
// wording ("try again in a moment …") instead of the connection wording.
// Now each join carries its own error and Activity reads the error of its own
// call. Unchanged: the re-read after a lost answer only (one, for X), the
// failure record for each, the exact wording for each case.
//
// MOCKED: liveChallengeServiceProvider (joins held per challenge, then failed
// in the same turn, X first), liveChallengesProvider at its seam (counts
// reads), every other read a fake PostgREST answering `[]`.
// HOW TO SEE IT FAIL: NOT at 4128c3c — there Activity read the shared field
// in the same synchronous run in which its own join set it (an async
// function's completion resumes its awaiter at once), so Y could not land in
// between and this test passes (log eng_ed_before.*): the hazard was latent.
// It fails as soon as anything async sits between the join's failure and the
// read of a shared error (mutant ED_m3: a shared field and one await; log
// eng_ed_m3.*, X shows the refusal wording). The per-call error removes the
// shared field, so no such gap can bring the misreading back.

class _Rest extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(Stream.value(utf8.encode('[]')), 200,
          request: request, headers: {'content-type': 'application/json'});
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

/// Each challenge's join waits on its own completer.
class _HeldSvc extends LiveChallengeService {
  final holds = <String, Completer<void>>{};
  final sent = <String>[];
  @override
  Future<void> joinChallenge(String challengeId) {
    sent.add(challengeId);
    return (holds[challengeId] = Completer<void>()).future;
  }
}

Challenge _challenge(String id, String title) => Challenge(
      id: id,
      title: title,
      description: '',
      type: ChallengeType.steps,
      status: ChallengeStatus.active,
      startDate: DateTime.now().subtract(const Duration(days: 1)),
      endDate: DateTime.now().add(const Duration(days: 10)),
      targetValue: 100,
      unit: 'steps',
      myProgress: 0,
      participantCount: 2,
      leaderboard: const [],
      rewards: const [],
      badges: const [],
      isJoined: false,
      coachName: '',
      emoji: '🏆',
    );

// Signed out on both sides (Supabase holds no session here and the screen's
// owner check compares it to currentUserProvider), as in
// activity_challenges_failure_said_test.dart: the owner is null and stays so.

const _lostWording =
    "Couldn't join this challenge — check your connection and try again.";
const _refusedWording = "Couldn't join this challenge — try again in a moment. "
    'If it keeps happening, contact support.';

Future<void> _frames(WidgetTester t, int n) async {
  for (var i = 0; i < n; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

String? _snackText(WidgetTester t) {
  final f = find.descendant(
      of: find.byType(SnackBar), matching: find.byType(Text));
  if (f.evaluate().isEmpty) return null;
  return t.widget<Text>(f.first).data;
}

void main() {
  setUpAll(() async {
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _Rest(),
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  testWidgets(
      "two joins out at once: X's lost answer says the connection wording, "
      "Y's refusal says its own — even when Y's failure lands last",
      (t) async {
    final reported = <AppFailure>[];
    setFailureSink(reported.add);
    addTearDown(resetFailureSink);
    final svc = _HeldSvc();
    var reads = 0;
    final c = ProviderContainer(overrides: [
      currentUserProvider.overrideWith((ref) => null),
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      confirmedCurrentProfileProvider.overrideWithValue(null),
      liveChallengeServiceProvider.overrideWithValue(svc),
      liveGroupsProvider.overrideWith((ref) async => const []),
      liveChallengesProvider.overrideWith((ref) async {
        ref.watch(currentUserProvider);
        reads++;
        return [_challenge('x', 'Ten K Steps'), _challenge('y', 'Push-up Week')];
      }),
    ]);
    addTearDown(c.dispose);
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(430, 900);
    addTearDown(t.view.reset);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: ActivityScreen())));
    await _frames(t, 6);
    await t.scrollUntilVisible(find.text('See All'), 300,
        scrollable: find.byType(Scrollable).first);
    await _frames(t, 6);

    final joins = find.text('Join');
    expect(joins, findsNWidgets(2), reason: 'premise: X and Y offer Join');
    await t.tap(joins.at(0));
    await t.pump();
    await t.tap(joins.at(1));
    await t.pump();
    expect(svc.sent, ['x', 'y'], reason: 'premise: both joins are out');
    final before = reads;

    // Same turn, X first: Y's failure is recorded before X's caller resumes.
    svc.holds['x']!.completeError(const SocketException('connection reset'));
    svc.holds['y']!.completeError(
        const PostgrestException(message: 'permission denied', code: '42501'));
    await _frames(t, 6);

    expect(reported.map((f) => f.origin),
        ['ChallengeNotifier.joinChallenge', 'ChallengeNotifier.joinChallenge'],
        reason: 'unchanged: each failure is recorded');
    expect(reads, before + 1,
        reason: "unchanged: X's lost answer reads the list again; Y's "
            'refusal reads nothing');
    expect(_snackText(t), _lostWording,
        reason: "THE defect: X's SnackBar read Y's refusal and gave the "
            'refusal wording for a lost answer');

    // X's SnackBar goes; Y's (queued) shows its own wording.
    await t.pump(const Duration(seconds: 5));
    await _frames(t, 10);
    expect(_snackText(t), _refusedWording,
        reason: "Y's refusal keeps the refusal wording");

    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  });

  testWidgets(
      'control: the reverse order (refusal first, lost answer last) says each '
      'its own wording too', (t) async {
    final reported = <AppFailure>[];
    setFailureSink(reported.add);
    addTearDown(resetFailureSink);
    final svc = _HeldSvc();
    final c = ProviderContainer(overrides: [
      currentUserProvider.overrideWith((ref) => null),
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      confirmedCurrentProfileProvider.overrideWithValue(null),
      liveChallengeServiceProvider.overrideWithValue(svc),
      liveGroupsProvider.overrideWith((ref) async => const []),
      liveChallengesProvider.overrideWith((ref) async =>
          [_challenge('x', 'Ten K Steps'), _challenge('y', 'Push-up Week')]),
    ]);
    addTearDown(c.dispose);
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(430, 900);
    addTearDown(t.view.reset);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: ActivityScreen())));
    await _frames(t, 6);
    await t.scrollUntilVisible(find.text('See All'), 300,
        scrollable: find.byType(Scrollable).first);
    await _frames(t, 6);
    final joins = find.text('Join');
    await t.tap(joins.at(0));
    await t.pump();
    await t.tap(joins.at(1));
    await t.pump();
    svc.holds['x']!.completeError(
        const PostgrestException(message: 'permission denied', code: '42501'));
    svc.holds['y']!.completeError(const SocketException('connection reset'));
    await _frames(t, 6);
    expect(_snackText(t), _refusedWording);
    await t.pump(const Duration(seconds: 5));
    await _frames(t, 10);
    expect(_snackText(t), _lostWording);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  });
}
