import 'dart:convert';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:circle_fitness/features/challenges/presentation/challenge_detail_screen.dart';
import 'package:circle_fitness/features/challenges/presentation/widgets/challenge_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 24 · F-06a (the decision-free part of M21 F-06): a challenge whose
// target is 0 read as 100% done.
//
// `Challenge.progressPercent` was `(myProgress / targetValue).clamp(0.0, 1.0)`.
// With `targetValue` 0 that is 0/0 = NaN (or x/0 = Infinity), and `clamp`
// returns its upper bound for both, so the detail's "My Progress" said 100%
// and every progress bar was full for a member who had done nothing. A target
// of 0 is reachable: the live read keeps a `target_value` of 0 (or below 1,
// which `toInt()` makes 0).
//
// Now guarded as Activity's challenge rows already are
// (activity_screen.dart, `c.targetValue > 0 ? … : 0.0`): no target is 0.0.
//
// MOCKED: the challenge (selectedChallengeProvider / the card's argument);
// a Supabase that answers every read []; signed out.
// HOW TO SEE IT FAIL: challenge_model.dart from
// cplus-run/mission24/impl/I3_AB/before/.

Challenge _challenge({required int target, required double progress}) =>
    Challenge(
      id: 'ch-1',
      title: 'Push week',
      description: '',
      type: ChallengeType.workout,
      status: ChallengeStatus.active,
      startDate: DateTime.now().subtract(const Duration(days: 2)),
      endDate: DateTime.now().add(const Duration(days: 20)),
      targetValue: target,
      unit: 'sessions',
      myProgress: progress,
      participantCount: 12,
      leaderboard: const [],
      rewards: const [],
      badges: const [],
      isJoined: true,
      coachName: '',
      emoji: '🏆',
    );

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

double? _barValue(WidgetTester t) => t
    .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
    .value;

Future<void> _showDetail(WidgetTester t, Challenge c) async {
  await t.binding.setSurfaceSize(const Size(500, 2000));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.pumpWidget(ProviderScope(
    overrides: [
      currentUserProvider.overrideWith((ref) => null),
      selectedChallengeProvider.overrideWith((ref) => c),
    ],
    child: const MaterialApp(home: ChallengeDetailScreen()),
  ));
  await t.pump(const Duration(seconds: 2)); // the entrance animations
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

  group('Challenge.progressPercent', () {
    test('THE defect: no target, no progress is 0, not 100%', () {
      expect(_challenge(target: 0, progress: 0).progressPercent, 0.0,
          reason: 'THE defect: 0/0 is NaN, which clamp made 1.0');
    });

    test('THE defect: no target, some progress is 0, not 100%', () {
      expect(_challenge(target: 0, progress: 5).progressPercent, 0.0,
          reason: 'THE defect: 5/0 is Infinity, which clamp made 1.0');
    });

    test('no target below 0 either: 0 (as Activity reads it)', () {
      expect(_challenge(target: -10, progress: 5).progressPercent, 0.0);
    });

    test('control: a real target reads as before', () {
      expect(_challenge(target: 20, progress: 4).progressPercent, 0.2);
      expect(_challenge(target: 20, progress: 0).progressPercent, 0.0);
      expect(_challenge(target: 20, progress: 20).progressPercent, 1.0);
      expect(_challenge(target: 20, progress: 30).progressPercent, 1.0,
          reason: 'past the target is still clamped to 100%');
    });
  });

  group('what the member reads', () {
    testWidgets('detail: "My Progress" is 0% and the bar is empty', (t) async {
      await _showDetail(t, _challenge(target: 0, progress: 0));
      expect(find.text('Push week'), findsOneWidget, reason: 'premise');
      expect(find.text('Your Progress'), findsOneWidget,
          reason: 'premise: joined and active, so the bar is drawn');
      expect(find.text('0%'), findsOneWidget,
          reason: 'THE defect: "100%" for a member who had done nothing');
      expect(find.text('100%'), findsNothing);
      expect(_barValue(t), 0.0, reason: 'THE defect: a full bar');
    });

    testWidgets('detail control: a real target still reads as before',
        (t) async {
      await _showDetail(t, _challenge(target: 20, progress: 4));
      expect(find.text('20%'), findsOneWidget);
      expect(_barValue(t), 0.2);
    });

    testWidgets('card: the progress bar is empty', (t) async {
      await t.binding.setSurfaceSize(const Size(500, 900));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(ProviderScope(
          child: MaterialApp(
              home: Scaffold(
                  body: ChallengeCard(
                      challenge: _challenge(target: 0, progress: 0),
                      index: 0)))));
      await t.pump(const Duration(seconds: 2)); // the entrance animation
      expect(find.text('Push week'), findsOneWidget, reason: 'premise');
      expect(_barValue(t), 0.0, reason: 'THE defect: a full bar');
    });
  });
}
