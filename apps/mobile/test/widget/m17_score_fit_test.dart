import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:circle_fitness/features/scoring/presentation/score_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';

// Mission 17 · UX-5 · Score → My Score at large text.
//
// The two stat cards (Lifetime, Badges) put the icon beside an unbounded
// value/label column inside half the width, and the hero's
// "<rank> · Level <n>" line was a Row that could not wrap: from 1.3× text, and
// at 320 dp from 1×, they overflowed. Above 1.3× the two cards are now one
// under the other, with the icon over the figure; the rank line wraps,
// centred; the figures are never shrunk. At 1× on a 390 dp phone the cards are
// side by side, as before (control).
//
// MOCKED (overridden providers, as m17_score_failed_reads_test.dart).
// HOW TO SEE IT FAIL: score_screen.dart from
// cplus-run/mission17/before_copies/ux5/ (failfirst/m17_ux5_prefix.log).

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

final _events = [
  {
    'action': 'workout_week_bonus',
    'points': 125,
    'created_at': '2026-12-05T18:00:00Z'
  },
  {
    'action': 'idle_penalty',
    'points': -5,
    'created_at': '2026-12-04T18:00:00Z'
  },
  {
    'action': 'challenge_complete',
    'points': 250,
    'created_at': '2026-12-03T18:00:00Z'
  },
];

Widget _screen() => ProviderScope(
      overrides: [
        myScoreProvider.overrideWith((ref) async => {
              'current_cycle_score': 1250,
              'lifetime_score': 12480,
              'level': 26,
              'rank': 'Platinum',
            }),
        recentScoreEventsProvider.overrideWith((ref) async => _events),
        allBadgesProvider.overrideWith((ref) async => const []),
        myBadgeIdsProvider
            .overrideWith((ref) async => {for (var i = 0; i < 12; i++) 'b$i'}),
        globalLeaderboardProvider.overrideWith((ref) async => const []),
      ],
      child: const MaterialApp(home: ScoreScreen()),
    );

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 10; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  /// My Score's list.
  Finder tab() => find.byType(ListView).first;

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets('$w dp at ${s}x: My Score fits, nothing shrunk', (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h, s);
        await t.pumpWidget(_screen());
        await _settle(t);
        expect(find.text('1250'), findsOneWidget, reason: 'premise: loaded');
        for (final text in [
          'Platinum · Level 26',
          '12480',
          'Lifetime',
          '12',
          'Badges',
          'All workouts this week',
          '+125',
          '−5',
        ]) {
          // The list builds what is near the screen: scroll to it.
          await t.scrollUntilVisible(
              find.descendant(of: tab(), matching: find.text(text)), 100,
              scrollable: find
                  .descendant(of: tab(), matching: find.byType(Scrollable))
                  .first);
          await t.pump();
        }
        expect(overflowsIn(t, seen, tab()), isEmpty,
            reason: 'THE defect: the stat cards / rank line overflowed');
        expectTextNotShrunk(t, tab(), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, tab());
      });
    }
  }

  testWidgets('control: at 1x on 390 dp the stat cards are side by side',
      (t) async {
    fitWindow(t, 390, 844, 1.0);
    await t.pumpWidget(_screen());
    await _settle(t);
    final life = t.getRect(find.text('Lifetime'));
    final badges =
        t.getRect(find.descendant(of: tab(), matching: find.text('Badges')));
    expect((life.center.dy - badges.center.dy).abs(), lessThan(1));
    expect(life.center.dx, lessThan(badges.center.dx));
  });

  // Mission 17 · REV-UI-3 (UI/shell review F3). The side-by-side check
  // counted the card's padding (2 × 16) but not its 1 dp border, which the
  // Container adds to it: in a 2 dp band of widths the cards stayed side by
  // side with a column 2 dp narrower than measured, and the figure broke
  // mid-number ("1248" over "0"). With 12480 lifetime points the band, measured
  // in the test font (revui34/revui3_probe_widths_prefix.log), is 379–382 dp:
  // 2 dp per card is 4 dp of screen. 380 is in it, 384 is not.
  // HOW TO SEE IT FAIL: score_screen.dart from
  // cplus-run/mission17/before_copies/revui3/ (failfirst/m17_revui3_prefix.log).
  testWidgets('380 dp at 1x: the lifetime figure is never broken', (t) async {
    final seen = recordOverflows();
    fitWindow(t, 380, 844, 1.0);
    await t.pumpWidget(_screen());
    await _settle(t);
    expect(find.text('12480'), findsOneWidget, reason: 'premise: loaded');
    expect(overflowsIn(t, seen, tab()), isEmpty);
    expectWholeOnOneLine(t, find.text('12480'));
  });

  testWidgets('control: 384 dp at 1x, the cards are side by side, whole',
      (t) async {
    fitWindow(t, 384, 844, 1.0);
    await t.pumpWidget(_screen());
    await _settle(t);
    final life = t.getRect(find.text('Lifetime'));
    final badges =
        t.getRect(find.descendant(of: tab(), matching: find.text('Badges')));
    expect((life.center.dy - badges.center.dy).abs(), lessThan(1));
    expectWholeOnOneLine(t, find.text('12480'));
  });
}
