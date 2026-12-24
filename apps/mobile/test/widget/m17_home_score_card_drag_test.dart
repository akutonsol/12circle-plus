import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/coaching_mode/domain/coaching_mode_provider.dart';
import 'package:circle_fitness/features/home/presentation/home_screen.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · review of UX-1 (UI/shell reviewer F1, P2) · the 12 Circle
// Score card on a Home that scrolls.
//
// The card opens the Wellness Pulse panel on a tap, or on a downward swipe
// (its own vertical-drag handler). UX-1 made Home's body scroll when it does
// not fit (320×568, large text). A vertical drag that started on the card
// then went to the card, not to the page: the page did not scroll from
// there, and a downward swipe meant to scroll back up opened the panel. At
// 3× the card is tall, so much of the screen would not scroll. Now the swipe
// opens the panel only while the body does not scroll (the layout it was
// designed for, unchanged: the control); a tap still opens it everywhere.
//
// MOCKED: fake PostgREST, overridden providers (as m17_home_fit_test.dart).
// HOW TO SEE IT FAIL: home_screen.dart from
// cplus-run/mission17/before_copies/revui/ (failfirst/m17_revui_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000017e1';

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() => server.reset());

  Future<void> pumpHome(WidgetTester t) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider.overrideWith((ref) async =>
            {'id': _uid, 'role': 'client', 'first_name': 'Jordan'}),
        coachingModeProvider.overrideWith((ref) => CoachingMode.selfGuided),
        tableTickerProvider.overrideWith((ref, table) => Stream<int>.value(0)),
        assignedWorkoutsProvider.overrideWith((ref) async => const []),
        assignedCoachProvider.overrideWith((ref) async => null),
        currentStreakProvider.overrideWith((ref) async => 12),
      ],
      child: const MaterialApp(home: HomeScreen()),
    ));
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// The card's own line (its title is also the panel's).
  Finder card() => find.text("Complete today's goals to earn points.");

  ScrollPosition body(WidgetTester t) => t
      .state<ScrollableState>(
          find.ancestor(of: card(), matching: find.byType(Scrollable)))
      .position;

  /// The panel slides down from above the screen: open when its title is on
  /// screen.
  bool panelOpen(WidgetTester t) =>
      t.getRect(find.text('Wellness Pulse')).top >= 0;

  /// Scrolls the body so the card is on screen, part way down.
  Future<void> cardInView(WidgetTester t) async {
    await t.ensureVisible(card());
    await t.pump();
    final p = body(t);
    expect(p.maxScrollExtent, greaterThan(0), reason: 'premise: Home scrolls');
    expect(p.pixels, greaterThan(0), reason: 'premise: room to scroll back');
  }

  group('320×568 at 3×: Home scrolls', () {
    testWidgets('a drag up that starts on the score card scrolls the page',
        (t) async {
      fitWindow(t, 320, 568, 3.0);
      await pumpHome(t);
      await cardInView(t);
      final before = body(t).pixels;
      await t.drag(card(), const Offset(0, -120));
      await settle(t);
      expect(body(t).pixels, greaterThan(before + 40),
          reason: 'THE defect: the card took the drag; the page did not move');
    });

    testWidgets(
        'a swipe down that starts on the card scrolls back up, '
        'and does not open the panel', (t) async {
      fitWindow(t, 320, 568, 3.0);
      await pumpHome(t);
      await cardInView(t);
      final before = body(t).pixels;
      await t.fling(card(), const Offset(0, 150), 1000);
      await settle(t);
      expect(panelOpen(t), isFalse,
          reason: 'THE defect: scrolling up opened Wellness Pulse');
      expect(body(t).pixels, lessThan(before),
          reason: 'THE defect: the page did not scroll back');
    });

    testWidgets('control: a tap on the card still opens the panel', (t) async {
      fitWindow(t, 320, 568, 3.0);
      await pumpHome(t);
      await cardInView(t);
      expect(panelOpen(t), isFalse, reason: 'premise: closed');
      await t.tap(card());
      await settle(t);
      expect(panelOpen(t), isTrue);
    });
  });

  testWidgets(
      'control: where Home does not scroll (390×844, 1×), '
      'a swipe down on the card opens the panel, as designed', (t) async {
    fitWindow(t, 390, 844, 1.0);
    await pumpHome(t);
    expect(body(t).maxScrollExtent, 0, reason: 'premise: one screen');
    expect(panelOpen(t), isFalse, reason: 'premise: closed');
    await t.fling(card(), const Offset(0, 150), 1000);
    await settle(t);
    expect(panelOpen(t), isTrue);
  });
}
