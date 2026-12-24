import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/coaching_mode/domain/coaching_mode_provider.dart';
import 'package:circle_fitness/features/home/presentation/home_screen.dart';
import 'package:circle_fitness/features/notifications/domain/notification_provider.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/train_hub_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 19 · test gap (M18 report §E item 12) · AW-5 on Home and the Train
// hub had no test of their own.
//
// M18 AW-5: while the coaching mode is unread, or its read failed, the
// screens do not take it for "self-guided":
// - Home draws NO mode card (it drew the self-guided "My Plan" card);
// - the Train hub's "My Program" tile says '…' (reading) or '—' (failed)
//   where it said "Your plan".
// Profile and Settings are covered by m18_coaching_mode_unknown_test.
//
// The code is already fixed, so these tests pass; they are shown to guard it
// by mutants that put the M17 behaviour back (post/aw5/mut_*.log).
//
// MOCKED: the coaching-mode notifier (held in one state), a signed-in fake
// server answering every read empty, and Home's / the hub's other reads.

const _uid = '00000000-0000-4000-8000-0000000a0019';

class _Held extends CoachingModeNotifier {
  _Held(Ref ref, AsyncValue<CoachingMode> s) : super(ref, '') {
    state = s;
  }
}

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });
  setUp(() => server.reset());

  final failed =
      AsyncValue<CoachingMode>.error(StateError('offline'), StackTrace.empty);
  const unread = AsyncValue<CoachingMode>.loading();

  Future<void> open(
      WidgetTester t, Widget screen, AsyncValue<CoachingMode> s) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(600, 3000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider.overrideWith((ref) async =>
            {'id': _uid, 'role': 'client', 'first_name': 'Jordan'}),
        coachingModeNotifierProvider.overrideWith((ref) => _Held(ref, s)),
        tableTickerProvider.overrideWith((ref, _) => Stream<int>.value(0)),
        memberPrefersMetricProvider.overrideWithValue(true),
        notificationsStreamProvider.overrideWith((ref) => const AsyncData([])),
        assignedWorkoutsProvider.overrideWith((ref) async => const []),
        assignedCoachProvider.overrideWith((ref) async =>
            {'id': 'coach-1', 'first_name': 'Sam', 'last_name': 'Rivera'}),
        currentStreakProvider.overrideWith((ref) async => 3),
      ],
      child: MaterialApp(home: screen),
    ));
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  Finder card(String type) =>
      find.byWidgetPredicate((w) => w.runtimeType.toString() == type);
  const cards = ['_MyPlanCard', '_CoachCard', '_AIInsightCard'];

  group('Home: the mode card', () {
    for (final (name, s) in [
      ('still reading', unread),
      ('failed read', failed)
    ]) {
      testWidgets('$name: no mode card (not the self-guided one)', (t) async {
        await open(t, const HomeScreen(), s);
        expect(find.byType(HomeScreen), findsOneWidget, reason: 'premise');
        for (final c in cards) {
          expect(card(c), findsNothing,
              reason: 'THE defect (M17): an unknown mode drew $c');
        }
        await close(t);
      });
    }

    testWidgets('control: a read mode draws its card', (t) async {
      await open(t, const HomeScreen(),
          const AsyncData<CoachingMode>(CoachingMode.selfGuided));
      expect(card('_MyPlanCard'), findsOneWidget);
      await close(t);
      await open(t, const HomeScreen(),
          const AsyncData<CoachingMode>(CoachingMode.coachGuided));
      expect(card('_CoachCard'), findsOneWidget);
      expect(card('_MyPlanCard'), findsNothing);
      await close(t);
    });
  });

  group('Train hub: "My Program"', () {
    Finder onTile(String text) => find.descendant(
        of: find.ancestor(
            of: find.text('My Program'), matching: card('_NavTile')),
        matching: find.text(text));

    testWidgets('still reading: "…", not "Your plan"', (t) async {
      await open(t, const TrainHubScreen(), unread);
      expect(find.text('My Program'), findsOneWidget, reason: 'premise');
      expect(onTile('…'), findsOneWidget);
      expect(onTile('Your plan'), findsNothing,
          reason: 'THE defect (M17): an unread mode read as self-guided');
      await close(t);
    });

    testWidgets('failed read: "—", not "Your plan"', (t) async {
      await open(t, const TrainHubScreen(), failed);
      expect(onTile('—'), findsOneWidget);
      expect(onTile('Your plan'), findsNothing,
          reason: 'THE defect (M17): a failed read read as self-guided');
      await close(t);
    });

    testWidgets('control: a read mode is named by its origin', (t) async {
      await open(t, const TrainHubScreen(),
          const AsyncData<CoachingMode>(CoachingMode.selfGuided));
      expect(onTile('Your plan'), findsOneWidget);
      await close(t);
      await open(t, const TrainHubScreen(),
          const AsyncData<CoachingMode>(CoachingMode.coachGuided));
      expect(onTile('Coach assigned'), findsOneWidget);
      await close(t);
    });
  });
}
