import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:circle_fitness/features/scoring/presentation/score_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 17 · UX-4 · the Score screen's remaining failed reads, shown as data.
//
// score_screen_says_a_failed_read_test.dart fixed the score itself and the
// leaderboard. Three reads still used `valueOrNull ?? <empty>`:
//  * recent points: a failed read said "Complete activities to start earning
//    points!" to a member who may have earned plenty;
//  * the badge catalogue: a failed read was "empty", and empty meant a
//    spinner — for ever;
//  * the member's own badges: a failed read drew every badge as not earned.
// Each now says the read failed, with Try again that re-reads it; real data
// and real emptiness are unchanged (the controls).
//
// MOCKED (overridden providers). HOW TO SEE IT FAIL: score_screen.dart from
// cplus-run/mission17/before_copies/ux4/ (failfirst/m17_ux4_prefix.log).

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

final _boom = Exception('offline');
const _badge = {
  'id': 'b1',
  'name': 'First Step',
  'icon': '🏅',
  'description': ''
};

/// Counts the reads of each provider, failing those in [failing].
class _Reads {
  _Reads(this.failing);
  final Set<String> failing;
  final count = <String, int>{};

  Future<T> read<T>(String name, T value) async {
    count[name] = (count[name] ?? 0) + 1;
    if (failing.contains(name)) throw _boom;
    return value;
  }
}

Widget _screen(_Reads r, {List<Map<String, dynamic>> events = const []}) =>
    ProviderScope(
      overrides: [
        myScoreProvider.overrideWith((ref) => r.read<Map<String, dynamic>?>(
            'score', {'current_cycle_score': 40, 'lifetime_score': 120})),
        recentScoreEventsProvider
            .overrideWith((ref) => r.read('events', events)),
        allBadgesProvider.overrideWith(
            (ref) => r.read<List<Map<String, dynamic>>>('badges', [_badge])),
        myBadgeIdsProvider
            .overrideWith((ref) => r.read<Set<String>>('earned', {'b1'})),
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

  Future<void> badgesTab(WidgetTester t) async {
    // The tab, not the My Score "Badges" stat.
    await t.tap(find.descendant(
        of: find.byType(TabBar), matching: find.text('Badges')));
    await _settle(t);
  }

  group('recent points', () {
    testWidgets(
        'a failed read is said, not "start earning points"; Try again '
        're-reads it', (t) async {
      final r = _Reads({'events'});
      await t.pumpWidget(_screen(r));
      await _settle(t);
      expect(find.text('40'), findsOneWidget,
          reason: 'premise: the score read');
      expect(find.textContaining('start earning points'), findsNothing,
          reason: 'THE defect: a failed read said there were no points');
      expect(find.text("Couldn't load your recent points."), findsOneWidget);
      final before = r.count['events']!;
      await t.tap(find.text('Try again'));
      await _settle(t);
      expect(r.count['events'], before + 1);
    });

    testWidgets('control: no events read as none', (t) async {
      await t.pumpWidget(_screen(_Reads({})));
      await _settle(t);
      expect(find.textContaining('start earning points'), findsOneWidget);
    });
  });

  group('badges', () {
    testWidgets('a failed catalogue read is said, not a spinner for ever',
        (t) async {
      final r = _Reads({'badges'});
      await t.pumpWidget(_screen(r));
      await _settle(t);
      await badgesTab(t);
      expect(find.text("Couldn't load your badges."), findsOneWidget,
          reason: 'THE defect: it spun for ever');
      expect(find.byType(CircularProgressIndicator), findsNothing);
      final before = r.count['badges']!;
      await t.tap(find.text('Try again'));
      await _settle(t);
      expect(r.count['badges'], before + 1);
    });

    testWidgets('a failed read of the earned badges is said, not "none earned"',
        (t) async {
      final r = _Reads({'earned'});
      await t.pumpWidget(_screen(r));
      await _settle(t);
      await badgesTab(t);
      expect(find.text('First Step'), findsNothing,
          reason: 'THE defect: every badge was drawn as not earned');
      expect(find.text("Couldn't load your badges."), findsOneWidget);
      final before = r.count['earned']!;
      await t.tap(find.text('Try again'));
      await _settle(t);
      expect(r.count['earned'], before + 1);
    });

    testWidgets(
        'control: the catalogue and earned badges read: the earned one '
        'is drawn as earned', (t) async {
      await t.pumpWidget(_screen(_Reads({})));
      await _settle(t);
      await badgesTab(t);
      expect(find.text('First Step'), findsOneWidget);
      final opacity = t.widget<Opacity>(find.ancestor(
          of: find.text('First Step'), matching: find.byType(Opacity)));
      expect(opacity.opacity, 1);
    });
  });
}
