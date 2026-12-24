import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:circle_fitness/features/challenges/presentation/challenge_detail_screen.dart';
import 'package:circle_fitness/features/challenges/presentation/challenges_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-31 · Challenges and a challenge's detail at large text.
//
// Found by a fit-matrix sweep (cplus-run/mission17/nufit/probe_prefix.log):
//  * Challenges: "My Active Challenges" beside its trophy; each active
//    challenge's name beside its percentage; a card's status pill beside a
//    long name (3x on 320–360 dp); "Your Progress" beside the figures; the
//    footer — participants, days left, a Spacer and Joined / Join — in one
//    Row (at every size in the test font).
//  * The detail: the header (emoji, name, "by <coach>") in a 220 dp app bar
//    that cannot grow — a long name overflowed it at every size; the
//    progress figure beside the goal; a reward's "Rank #N" beside its title
//    (3x); a leaderboard row's name beside its "You" tag, and its score
//    beside the name (2x–3x).
// Pairs spread to the two ends use SpreadWrap (UX-21); a pill or a score
// goes under the name when beside it it would need more than 30% of the row
// (the precedent of OD-M17-17 item 17); the app bar's height grows with the
// header it holds (220 dp as before when that fits). Nothing is shrunk.
//
// Harness: a signed-in member over the row-checking PostgREST with one active
// challenge the member has joined (the list), and the same challenge as the
// selected one (the detail). MOCKED.
// HOW TO SEE IT FAIL: challenges_screen.dart, challenge_detail_screen.dart,
// widgets/challenge_card.dart and widgets/leaderboard_tile.dart from
// cplus-run/mission17/before_copies/ux31/ (failfirst/m17_ux31_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f4557';
const _title = 'Ten Thousand Steps Every Day For A Month';
const _about =
    'Walk at least ten thousand steps every day; the leaderboard updates hourly.';

Challenge _challenge() => Challenge(
      id: 'ch-1',
      title: _title,
      description: _about,
      type: ChallengeType.steps,
      status: ChallengeStatus.active,
      startDate: DateTime.now().subtract(const Duration(days: 5)),
      endDate: DateTime.now().add(const Duration(days: 20)),
      targetValue: 300000,
      unit: 'steps',
      myProgress: 126001,
      participantCount: 128,
      leaderboard: [
        LeaderboardEntry(
            userId: 'u1',
            userName: 'Maximiliana Featherstonehaugh',
            rank: 1,
            progress: 0.9,
            score: 271234,
            isMe: false),
        LeaderboardEntry(
            userId: _uid,
            userName: 'Jo Park',
            rank: 2,
            progress: 0.42,
            score: 126001,
            isMe: true),
      ],
      rewards: [
        ChallengeReward(
            title: 'Gold finisher medal',
            description: 'For the top three',
            emoji: '🥇',
            requiredRank: 3),
      ],
      badges: [
        ChallengeBadge(
            id: 'b1',
            name: 'Step Master',
            emoji: '👟',
            type: BadgeType.gold,
            description: 'Finish the month'),
      ],
      isJoined: true,
      coachName: 'Coach Alexandria-Josephine Okonkwo',
      emoji: '👟',
    );

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    final c = _challenge();
    server.reads['challenges'] = [
      {
        'id': 'ch-1',
        'title': _title,
        'description': _about,
        'type': 'steps',
        'status': 'active',
        'start_date': c.startDate.toIso8601String(),
        'end_date': c.endDate.toIso8601String(),
        'target_value': 300000,
        'unit': 'steps',
        'emoji': '👟',
        'created_at': '2026-11-01T00:00:00Z',
      },
    ];
    server.reads['challenge_participants'] = [
      {
        'challenge_id': 'ch-1',
        'user_id': _uid,
        'current_progress': 126001,
        'joined_at': '2026-11-02T00:00:00Z',
      },
    ];
  });

  Future<void> open(WidgetTester t, Widget screen) async {
    final router =
        GoRouter(routes: [GoRoute(path: '/', builder: (_, __) => screen)]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(overrides: [
      selectedChallengeProvider.overrideWith((ref) => _challenge()),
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

  // Each screen, and a text that says it is shown with its content.
  final screens = <String, (Widget Function(), String)>{
    'Challenges': (() => const ChallengesScreen(), 'Joined'),
    'Challenge detail': (
      () => const ChallengeDetailScreen(),
      'Gold finisher medal'
    ),
  };

  for (final MapEntry(key: name, value: (screen, premise)) in screens.entries) {
    group(name, () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk', (t) async {
            final seen = recordOverflows();
            fitWindow(t, w, h * 4, s);
            await open(t, screen());
            expect(find.text(premise), findsWidgets, reason: 'premise');
            expect(overflowsIn(t, seen, find.byType(Router<Object>)), isEmpty,
                reason: 'THE defect: a row overflowed');
            expectTextNotShrunk(t, find.byType(Router<Object>), s);
            // M17 · UX-52: and no text cut off by a fixed-size box. The
            // tab labels are not checked: Flutter fixes a tab's height, as
            // an app bar's (recorded on UX-51). Mission 18 · R4-F5: only on
            // the screen that has tabs ('Challenges'); the others are checked whole,
            // and a cut tab label is printed (M18-EXEMPT-CUT).
            expectNoTextClipped(t, find.byType(Router<Object>),
                alsoExempt: name == 'Challenges' ? {TabBar} : const {});
            await close(t);
          });
        }
      }
    });
  }

  /// [b] is on [a]'s line, well to its right. Measured from [a]'s start: a
  /// name that fills its row (Expanded) has a box as wide as the row.
  void spread(WidgetTester t, Finder a, Finder b, {double tolerance = 2}) {
    final ra = t.getRect(a);
    final rb = t.getRect(b);
    expect(rb.center.dy, closeTo(ra.center.dy, tolerance), reason: 'one line');
    expect(rb.left, greaterThan(ra.left + 400), reason: 'at the right');
  }

  // Controls: at 1x and 1.3x on a wide phone (860 dp in the test font is
  // about 430 dp in a real one) the layout is as before.
  for (final s in [1.0, 1.3]) {
    testWidgets('control at ${s}x (860 dp): Challenges as before', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const ChallengesScreen());
      // The summary: a challenge's name and its percentage.
      spread(t, find.text('👟 $_title'), find.text('42%'));
      // A card: the status pill at the right, beside the name.
      final name = t.getRect(find.text(_title).last);
      final pill = t.getRect(find.text('Active').last);
      expect(pill.left, greaterThan(name.left + 400));
      expect(pill.top, lessThan(name.bottom));
      spread(t, find.text('Your Progress'), find.text('126001 / 300000 steps'));
      // The footer: Joined at the right of the participants.
      spread(t, find.textContaining('participant'), find.text('Joined'),
          tolerance: 4);
      await close(t);
    });

    testWidgets('control at ${s}x (860 dp): the detail as before', (t) async {
      fitWindow(t, 860, 844 * 4, s);
      await open(t, const ChallengeDetailScreen());
      if (s == 1.0) {
        expect(t.getSize(find.byType(FlexibleSpaceBar)).height, 220,
            reason: 'the header keeps its 220 dp when it fits');
      }
      spread(t, find.text('126001 steps'), find.text('Goal: 300000 steps'),
          tolerance: 8);
      final reward = t.getRect(find.text('Gold finisher medal'));
      final rank = t.getRect(find.text('Rank #3'));
      expect(rank.left, greaterThan(reward.left + 400));
      expect(rank.top, lessThan(reward.bottom + 20));
      spread(t, find.text('You').first, find.text('126,001'), tolerance: 12);
      await close(t);
    });
  }
}
