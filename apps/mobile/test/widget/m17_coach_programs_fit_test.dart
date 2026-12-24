import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/coach_copilot_screen.dart';
import 'package:circle_fitness/features/coach/presentation/coach_video_response_screen.dart';
import 'package:circle_fitness/features/coach/presentation/dynamic_program_builder_screen.dart';
import 'package:circle_fitness/features/coach/presentation/program_builder_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-23 · a coach's program tools at large text.
//
// Found by a fit-matrix sweep of the program library, the program builder,
// the dynamic program builder, Coach Copilot and a video response: only the
// dynamic builder overflowed — its "Sessions / week" label was unbounded
// beside the slider (from 1.3x on 320 dp, and from 2x on every phone). The
// label now goes above the slider when beside it the slider would keep less
// than 120 dp. Nothing is shrunk. The other four are kept as guards.
//
// Harness: a signed-in coach over the row-checking PostgREST; the coach's
// clients overridden; the screens in a GoRouter. MOCKED.
// HOW TO SEE IT FAIL: dynamic_program_builder_screen.dart from
// cplus-run/mission17/before_copies/ux23/ (failfirst/m17_ux23_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f4548';
const _program = 'Upper Body Hypertrophy Block — Twelve Weeks';
const _workout = 'Upper Body Push — Heavy Bench Focus';

final _prog = <String, dynamic>{
  'id': 'wp-1',
  'name': _program,
  'difficulty': 'intermediate',
  'duration_weeks': 12,
  'coach_id': _uid,
  'engine_generated': false,
  'program_workouts': [
    {'count': 1}
  ],
};

/// Mission 18 · R4-F3: screens with no horizontal list in their source (so
/// expectStripTextNotClipped has nothing to measure on them). Checked by
/// grepping each screen's file for `Axis.horizontal`: none.
const _noStrip = {
  'Program Library',
  'Program Builder',
  'Dynamic Program Builder',
  'Video Response'
};

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.reads['workout_programs'] = [_prog];
    server.reads['program_workouts'] = [
      {
        'id': 'pw-1',
        'program_id': 'wp-1',
        'week_number': 1,
        'day_of_week': 'Monday',
        'sort_order': 0,
        'title': _workout,
        'estimated_minutes': 65,
        'exercises': [
          {
            'name': 'Barbell Bench Press',
            'sets': 5,
            'reps': '5',
            'rest_seconds': 180
          },
        ],
      },
    ];
  });

  Future<void> open(WidgetTester t, Widget screen) async {
    final router =
        GoRouter(routes: [GoRoute(path: '/', builder: (_, __) => screen)]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
        coachClientsProvider.overrideWith((ref) async => [
              {
                'id': 'c1',
                'first_name': 'Maximiliana',
                'last_name': 'Featherstonehaugh'
              },
            ]),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    for (var i = 0; i < 8; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  // Each screen, and a text that says it is shown with its content.
  final screens = <String, (Widget Function(), String)>{
    'Program Library': (() => const ProgramLibraryScreen(), _program),
    'Program Builder': (
      () => ProgramBuilderScreen(program: _prog, owner: _uid),
      _workout
    ),
    'Dynamic Program Builder': (
      () => const DynamicProgramBuilderScreen(),
      'Sessions / week'
    ),
    'Coach Copilot': (
      () => const CoachCopilotScreen(),
      'Maximiliana Featherstonehaugh'
    ),
    'Video Response': (
      () => const CoachVideoResponseScreen(
          clientId: 'c1', clientName: 'Maximiliana Featherstonehaugh'),
      'Send to Client'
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
            // M17 · UX-48: and no chip's words cut off by its strip.
            expectStripTextNotClipped(t, find.byType(Router<Object>),
                noStripReason: _noStrip.contains(name)
                    ? 'no horizontal list on this screen'
                    : null);
            // M17 · UX-50: nor any text's, anywhere on the screen.
            expectNoTextClipped(t, find.byType(Router<Object>));
            await close(t);
          });
        }
      }
    });
  }

  // 860 dp in the test font is about 430 dp on a phone.
  testWidgets(
      'control at 1x (860 dp): "Sessions / week" beside its slider, '
      'as before', (t) async {
    fitWindow(t, 860, 844 * 4, 1.0);
    await open(t, const DynamicProgramBuilderScreen());
    final label = t.getRect(find.text('Sessions / week'));
    final slider = t.getRect(find.byType(Slider));
    expect(slider.left, greaterThanOrEqualTo(label.right - 0.5));
    expect(slider.top, lessThan(label.bottom), reason: 'same row');
    await close(t);
  });
}
