import 'dart:convert';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:circle_fitness/features/challenges/presentation/challenge_detail_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 24 · M23-CL-N4 (test only): the challenge detail's "Days Left" stat
// (challenge_detail_screen.dart, `_buildStatCard(… 'Days Left' …)`) is the
// third surface of M23 F-10's calendar-day count, and had no direct test.
//
// This pins it on the real clock: a challenge ending N calendar days from
// today reads N under "Days Left", and one that has ended reads 0 (the
// screen's own clamp). It pins current, correct behaviour; it is not a
// fail-first test. The old hours-based count (`endDate.difference(now)
// .inDays`) read N-1 for most of the day, so a return to it fails here (see
// notes.md, mutants).
//
// MOCKED: the challenge (selectedChallengeProvider); a Supabase that answers
// every read []; signed out.

Challenge _challenge(DateTime end) => Challenge(
      id: 'ch-1',
      title: 'Push week',
      description: '',
      type: ChallengeType.workout,
      status: ChallengeStatus.active,
      startDate: DateTime(2026, 11, 1),
      endDate: end,
      targetValue: 20,
      unit: 'sessions',
      myProgress: 4,
      participantCount: 12,
      leaderboard: const [],
      rewards: const [],
      badges: const [],
      isJoined: false,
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

/// The figure drawn above [label] in its stat card.
String _stat(WidgetTester t, String label) {
  final card =
      find.ancestor(of: find.text(label), matching: find.byType(Column)).first;
  final texts = t
      .widgetList<Text>(find.descendant(of: card, matching: find.byType(Text)))
      .map((w) => w.data)
      .where((s) => s != label)
      .toList();
  expect(texts, hasLength(1), reason: 'premise: one figure per stat card');
  return texts.single!;
}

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

  // On the real clock, as M23's F-10 card and Activity cases: a run that
  // crosses local midnight between building the date and drawing it can read
  // one day off (a window of about a second).
  DateTime day(int fromToday) {
    final n = DateTime.now();
    return DateTime(n.year, n.month, n.day + fromToday);
  }

  for (final (n, said) in [(1, '1'), (5, '5'), (9, '9')]) {
    testWidgets('ending in $n calendar days: "Days Left" reads $said',
        (t) async {
      await _showDetail(t, _challenge(day(n)));
      expect(find.text('Push week'), findsOneWidget, reason: 'premise');
      expect(_stat(t, 'Participants'), '12', reason: 'premise');
      expect(_stat(t, 'Days Left'), said,
          reason: 'calendar days from today to the end day (M23 F-10); the '
              'hours-based count read ${n - 1}');
    });
  }

  testWidgets('ending today: "Days Left" reads 0 (exclusive, as before)',
      (t) async {
    await _showDetail(t, _challenge(day(0)));
    expect(_stat(t, 'Days Left'), '0');
  });

  testWidgets('ended three days ago: "Days Left" reads 0, not -3', (t) async {
    await _showDetail(t, _challenge(day(-3)));
    expect(_stat(t, 'Days Left'), '0', reason: 'the screen\'s own clamp');
  });
}
