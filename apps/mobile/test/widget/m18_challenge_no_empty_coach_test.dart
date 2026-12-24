import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:circle_fitness/features/challenges/presentation/challenge_detail_screen.dart';
import 'package:circle_fitness/features/challenges/presentation/challenges_screen.dart';
import 'package:circle_fitness/features/challenges/presentation/widgets/challenge_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/row_checking_postgrest.dart';

/// M18 BK-9 · every live challenge is built with `coachName: ''`, so the
/// detail header read "by " with no name and each card drew an empty line
/// under its title. A name prefix is not drawn without a name (the decision-
/// free half, as M18-CH4: reading the coach's name is the fuller fix).
const _uid = '00000000-0000-4000-8000-0000000b0009';

Challenge _challenge({String coach = ''}) => Challenge(
      id: 'ch-1',
      title: 'Ten Thousand Steps',
      description: '',
      type: ChallengeType.steps,
      status: ChallengeStatus.active,
      startDate: DateTime.now().subtract(const Duration(days: 5)),
      endDate: DateTime.now().add(const Duration(days: 20)),
      targetValue: 300000,
      unit: 'steps',
      myProgress: 0,
      participantCount: 3,
      leaderboard: const [],
      rewards: const [],
      badges: const [],
      isJoined: false,
      coachName: coach,
      emoji: '👟',
    );

void main() {
  final server = RowCheckingPostgrest(_uid);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    final n = DateTime.now();
    String day(int o) {
      final d = DateTime(n.year, n.month, n.day + o);
      return '${d.year}-${d.month.toString().padLeft(2, '0')}-'
          '${d.day.toString().padLeft(2, '0')}';
    }

    server.reads['challenges'] = [
      {
        // A description, so the only line that can be empty is the coach's.
        'id': 'ch-1', 'title': 'Ten Thousand Steps',
        'description': 'Walk daily.',
        'type': 'steps', 'status': 'active', 'start_date': day(-5),
        'end_date': day(20), 'target_value': 300000, 'unit': 'steps',
        'emoji': '👟', 'created_at': '2026-11-01T00:00:00Z',
      },
    ];
    server.reads['challenge_participants'] = [];
  });

  Future<void> open(WidgetTester t, Widget screen, {String coach = ''}) async {
    await t.binding.setSurfaceSize(const Size(500, 1600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final router =
        GoRouter(routes: [GoRoute(path: '/', builder: (_, __) => screen)]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(overrides: [
      selectedChallengeProvider.overrideWith((ref) => _challenge(coach: coach)),
    ], child: MaterialApp.router(routerConfig: router)));
    for (var i = 0; i < 10; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  testWidgets('detail: no bare "by " when no coach is named', (t) async {
    await open(t, const ChallengeDetailScreen());
    expect(find.text('Ten Thousand Steps'), findsWidgets, reason: 'premise');
    expect(find.text('by '), findsNothing);
    await close(t);
  });

  testWidgets('detail control: a named coach is still drawn', (t) async {
    await open(t, const ChallengeDetailScreen(), coach: 'Nadia');
    expect(find.text('by Nadia'), findsOneWidget);
    await close(t);
  });

  testWidgets('card: no empty coach line under the title', (t) async {
    await open(t, const ChallengesScreen());
    final card = find.byType(ChallengeCard);
    expect(card, findsOneWidget, reason: 'premise: the live row is listed');
    expect(
        find.descendant(
            of: card,
            matching: find.byWidgetPredicate((w) => w is Text && w.data == '')),
        findsNothing);
    await close(t);
  });
}
