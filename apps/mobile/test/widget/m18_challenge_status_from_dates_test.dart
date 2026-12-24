import 'package:circle_fitness/features/challenges/presentation/challenges_screen.dart';
import 'package:circle_fitness/features/challenges/presentation/widgets/challenge_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

/// M18 BK-3 · every live challenge was built `status: active`, whatever its
/// dates. Nothing ever moves `challenges.status` off 'active', so an ended
/// challenge was offered for Join with "-1 days left", one that starts next
/// week was "Active", and the Upcoming and Completed tabs always read (0).
/// The status is now read from the member's calendar days, as the sample
/// service and the class schedule already do. (Whether the server should stop
/// a join after the end is not decided here: R-RM3-01.)
const _uid = '00000000-0000-4000-8000-0000000b0003';

String _day(int offset) {
  final n = DateTime.now();
  final d = DateTime(n.year, n.month, n.day + offset);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${d.year}-${two(d.month)}-${two(d.day)}';
}

Map<String, dynamic> _row(
        String id, String title, int startOffset, int endOffset) =>
    {
      'id': id,
      'title': title,
      'description': '',
      'type': 'workout',
      'status': 'active',
      'start_date': _day(startOffset),
      'end_date': _day(endOffset),
      'target_value': 20,
      'unit': 'sessions',
      'emoji': '🏆',
      'created_at': '2026-11-01T00:00:00Z',
    };

void main() {
  final server = RowCheckingPostgrest(_uid);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    server.reads['challenge_participants'] = [];
  });

  Future<void> open(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 1600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ChallengesScreen())));
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('a challenge that ended yesterday is Completed', (t) async {
    server.reads['challenges'] = [_row('ch-old', 'Old push', -30, -1)];
    await open(t);
    expect(find.text('Completed (1)'), findsOneWidget);
    expect(find.text('Active (0)'), findsOneWidget);
    expect(find.textContaining('-1'), findsNothing);

    // M18 · FT-4: build the Completed card itself — it is the one that used
    // to offer Join with "-1 days left".
    await t.tap(find.text('Completed (1)'));
    await t.pumpAndSettle();
    final card = find.byType(ChallengeCard);
    expect(card, findsOneWidget);
    Finder onCard(Finder f) => find.descendant(of: card, matching: f);
    expect(onCard(find.text('Old push')), findsOneWidget);
    expect(onCard(find.text('Join')), findsNothing,
        reason: 'an ended challenge is not offered for Join');
    expect(onCard(find.textContaining('left')), findsNothing,
        reason: 'no days-left count on an ended challenge');
    expect(onCard(find.textContaining('-')), findsNothing);
  });

  testWidgets('a challenge that starts next week is Upcoming', (t) async {
    server.reads['challenges'] = [_row('ch-new', 'New push', 7, 37)];
    await open(t);
    expect(find.text('Upcoming (1)'), findsOneWidget);
    expect(find.text('Active (0)'), findsOneWidget);
  });

  testWidgets('control: one running now, and on its last day, is Active',
      (t) async {
    server.reads['challenges'] = [
      _row('ch-now', 'Now push', -3, 10),
      _row('ch-last', 'Last day push', -10, 0),
      _row('ch-first', 'First day push', 0, 10),
    ];
    await open(t);
    expect(find.text('Active (3)'), findsOneWidget);
    // M18 · FT-4: scoped to the cards, so a '-' elsewhere on the screen
    // cannot pass or fail this.
    final cards = find.byType(ChallengeCard);
    expect(cards, findsNWidgets(3));
    expect(find.descendant(of: cards, matching: find.textContaining('-')),
        findsNothing,
        reason: 'no negative day count on the last day');
    expect(find.descendant(of: cards, matching: find.text('0 days left')),
        findsOneWidget,
        reason: 'the last-day challenge reads 0 days left');
  });
}
