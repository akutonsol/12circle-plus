// Mission 17 · UX-59 · the coach's dashboard at large text.
//
// The coach's home had no fit-matrix test (UX-3 covered only its bottom nav;
// UX-8, UX-9 and UX-10 single controls). Each of its five tabs — Clients,
// Requests, Check-Ins, Workouts, Leaderboard — at every phone and text scale
// (fitPhones × fitScales), with long names: no row overflows, no text is
// shrunk or cut off. The tab labels are exempt from the clip check, as on
// Challenges and Create Exercise: Flutter fixes a tab's height.
//
// Harness: the real screen, its reads overridden with rows (as
// m17_roster_review_test). MOCKED.

import 'package:circle_fitness/core/widgets/avatar_initial.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

const _uid = '00000000-0000-4000-8000-0000000017e9';
const _longName = 'Maximiliana';
const _longLast = 'Featherstonehaugh-Okonkwo';
const _workout = 'Upper Body Hypertrophy Block';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  final now = DateTime.now().toUtc();
  final clients = <Map<String, dynamic>>[
    {'id': 'c1', 'first_name': _longName, 'last_name': _longLast},
    {'id': 'c2', 'first_name': 'Ana', 'last_name': 'Lee'},
  ];
  final checkins = <Map<String, dynamic>>[
    {
      'id': 'k1',
      'user_id': 'c1',
      'mood': 2,
      'stress_level': 8,
      'energy_level': 3,
      'notes': 'Knee felt sore after the long run; slept badly all week.',
      'created_at': now.toIso8601String(),
    },
  ];
  final workouts = <Map<String, dynamic>>[
    {
      'id': 'w1',
      'user_id': 'c1',
      'workout_title': _workout,
      'duration_minutes': 75,
      'completed_at': now.subtract(const Duration(hours: 3)).toIso8601String(),
    },
  ];

  Future<void> show(WidgetTester t) async {
    final router = GoRouter(initialLocation: '/coach-dashboard', routes: [
      GoRoute(
          path: '/coach-dashboard',
          builder: (_, __) => const CoachDashboardScreen()),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        coachClientsProvider
            .overrideWith((ref) async => ownedBy(_uid, clients)),
        clientCheckinsProvider
            .overrideWith((ref) async => ownedBy(_uid, checkins)),
        clientWorkoutLogsProvider
            .overrideWith((ref) async => ownedBy(_uid, workouts)),
        coachNotificationsProvider
            .overrideWith((ref) => Stream.value(const [])),
        currentUserProfileProvider.overrideWith((ref) async => null),
        currentUserDisplayNameProvider.overrideWithValue('Coach'),
        pendingRequestsProvider.overrideWith((ref) async => ownedBy(_uid, [
              {
                'id': 'r1',
                'client_id': 'c9',
                'request_message': 'I would like help training for my '
                    'first half marathon this spring.',
                'profile': {
                  'first_name': 'Alexandria-Josephine',
                  'last_name': 'Okonkwo-Barrington',
                  'email': 'alexandria.okonkwo@example.test',
                },
              },
            ])),
        coachSubmittedCheckinsProvider.overrideWith((ref) async => const []),
        coachLeaderboardProvider.overrideWith((ref) async => ownedBy(_uid, [
              {
                'profile': {'first_name': _longName, 'last_name': _longLast},
                'total_score': 1240,
                'workout_points': 820,
                'nutrition_points': 300,
                'habits_points': 120,
              },
            ])),
        coachTriageSignalsProvider
            .overrideWith((ref) async => ownedBy(_uid, <ClientSignals>[])),
        coachAiSignalsProvider.overrideWith((ref) async => const []),
        sentInvitesProvider.overrideWith((ref) async => const []),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> unmount(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  }

  // Each tab, and a text that says it is drawn with its rows.
  const tabs = <int, (String, String)>{
    0: ('Clients', _longName),
    1: ('Requests', 'Alexandria-Josephine Okonkwo-Barrington'),
    2: ('Check-Ins', '"Knee felt sore'),
    3: ('Workouts', _workout),
    4: ('Leaderboard', '1240'),
  };

  for (final MapEntry(key: i, value: (name, premise)) in tabs.entries) {
    group(name, () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk', (t) async {
            final seen = recordOverflows();
            // The Clients list is long at 3x; a taller window builds it all.
            fitWindow(t, w, h * (i == 0 ? 8 : 4), s);
            await show(t);
            t.widget<TabBar>(find.byType(TabBar)).controller!.index = i;
            for (var k = 0; k < 6; k++) {
              await t.pump(const Duration(milliseconds: 100));
            }
            expect(find.textContaining(premise), findsWidgets,
                reason: 'premise: the $name tab with its rows');
            expect(overflowsIn(t, seen, find.byType(Router<Object>)), isEmpty,
                reason: 'THE defect: a row overflowed');
            // An avatar's initial is drawn unscaled, as Flutter's own
            // CircleAvatar draws it: the circle does not grow (UX-59).
            expectTextNotShrunk(t, find.byType(Router<Object>), s,
                alsoExempt: {AvatarInitial});
            expectNoTextClipped(t, find.byType(Router<Object>),
                alsoExempt: {TabBar});
            await unmount(t);
          });
        }
      }
    });
  }
}
