// Mission 24 · Item 3 · E · M23-CO-F10 (test only) · Weekly Review: the
// roster fails when it is read AGAIN, after a good read.
//
// M23 C-14 put "Couldn't load your clients" (SectionLoadFailure) in place of
// the CLIENT picker when coachClientsProvider is in error. Its test fails
// only the FIRST read. A read after a good one fails differently: Riverpod
// keeps the previous roster in the AsyncError, and `.when` then takes its
// `error:` arm, which draws nothing — so only the screen's `hasError` check
// says it. This pins that check for both ways a roster is read again: a
// watched dependency changing (as the relationships ticker does) and an
// invalidation.
//
// Harness: m23_p3_c14_weekly_review_roster_failure_test.dart's, with a test
// provider the roster watches. MOCKED.
// HOW TO SEE IT FAIL: drop the `if (clients.hasError)` branch in
// weekly_review_screen.dart (mutant CO-F10_m7, logs/).
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/weekly_review_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show coachClientsProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

const _uid = '00000000-0000-4000-8000-0000000cc2f1';

/// Bumped to make the roster read again, as a watched dependency would.
final _rosterTick = StateProvider<int>((ref) => 0);

const _sam = {'id': 'c1', 'first_name': 'Sam'};

void main() {
  final server = RowCheckingPostgrest(_uid);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.reads['workout_programs'] = [
      {'id': 'p1', 'name': 'Strength block', 'coach_id': _uid},
    ];
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// Each roster read takes the next answer: an exception is thrown,
  /// anything else is the roster. The first answer must be a roster.
  Future<ProviderContainer> open(WidgetTester t, List<Object> answers) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    var read = 0;
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(User(
          id: _uid,
          appMetadata: const {},
          userMetadata: const {},
          aud: 'authenticated',
          createdAt: '2026-11-01T00:00:00Z',
        )),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
        coachClientsProvider.overrideWith((ref) async {
          ref.watch(_rosterTick);
          final a = answers[read++];
          if (a is Exception) throw a;
          return a as List<Map<String, dynamic>>;
        }),
      ],
      child: const MaterialApp(home: WeeklyReviewScreen()),
    ));
    await settle(t);
    expect(find.text('Strength block'), findsOneWidget, reason: 'premise');
    expect(find.text('CLIENT'), findsOneWidget,
        reason: 'premise: the first read was good');
    expect(find.text('Sam'), findsOneWidget, reason: 'premise');
    return ProviderScope.containerOf(
        t.element(find.byType(WeeklyReviewScreen)));
  }

  void saysTheRosterFailed(WidgetTester t) {
    expect(find.text("Couldn't load your clients"), findsOneWidget,
        reason: 'a failed re-read must be said, not drawn as nothing');
    expect(find.text(_otherwiseHint), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Try again'), findsOneWidget);
    expect(find.text('CLIENT'), findsNothing);
    expect(find.text('Sam'), findsNothing,
        reason: 'the previous roster is not shown as if it were current');
  }

  testWidgets('read again because a watched dependency changed, and failed',
      (t) async {
    final c = await open(t, [
      [_sam],
      Exception('offline'),
    ]);
    c.read(_rosterTick.notifier).state++;
    await settle(t);
    saysTheRosterFailed(t);
  });

  testWidgets('read again because it was invalidated, and failed', (t) async {
    final c = await open(t, [
      [_sam],
      Exception('offline'),
    ]);
    c.invalidate(coachClientsProvider);
    await settle(t);
    saysTheRosterFailed(t);
  });

  testWidgets('Try again after a failed re-read shows the roster again',
      (t) async {
    final c = await open(t, [
      [_sam],
      Exception('offline'),
      [_sam],
    ]);
    c.read(_rosterTick.notifier).state++;
    await settle(t);
    saysTheRosterFailed(t);
    await t.tap(find.widgetWithText(TextButton, 'Try again'));
    await settle(t);
    expect(find.text("Couldn't load your clients"), findsNothing);
    expect(find.text('CLIENT'), findsOneWidget);
    expect(find.text('Sam'), findsOneWidget);
  });
}

// SectionLoadFailure.otherwiseHint, spelled here so this file asserts the
// words a coach sees, not only the constant.
const _otherwiseHint =
    'Try again in a moment. If it keeps happening, contact support.';
