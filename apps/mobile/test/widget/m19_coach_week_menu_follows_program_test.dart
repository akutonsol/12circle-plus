import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/continuous_coaching_screen.dart';
import 'package:circle_fitness/features/coach/presentation/weekly_review_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 19 · core sweep AJ-1 · the coach's week menu was W1–W12 for every
// program.
//
// Weekly Review and Continuous Coaching offered "Completed week" W1…W12
// whatever the program: a coach with a 16-week program (the Program Designer
// saves `duration_weeks`, M15 WR-4) could never review, evaluate or
// regenerate weeks 13–16, and a 4-week program offered W5–W12, which do not
// exist. The menu now runs to the chosen program's `duration_weeks` (12, the
// column's default, when a row has none), and a week past the new program's
// end is brought back to its last week.
//
// MOCKED: as m17_continuous_coaching_fit_test (RowCheckingPostgrest; the
// role read).
// HOW TO SEE IT FAIL: weekly_review_screen.dart and
// continuous_coaching_screen.dart from cplus-run/mission19/before_copies/aj1/.

const _uid = '00000000-0000-4000-8000-0000000a1901';

void main() {
  final server = RowCheckingPostgrest(_uid);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    server.reads['workout_programs'] = [
      {
        'id': 'p16',
        'name': 'Sixteen block',
        'coach_id': _uid,
        'duration_weeks': 16
      },
      {'id': 'p4', 'name': 'Four block', 'coach_id': _uid, 'duration_weeks': 4},
      {'id': 'pn', 'name': 'Plain block', 'coach_id': _uid},
    ];
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  Future<void> pump(WidgetTester t, [int n = 4]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 200));
    }
  }

  Future<void> open(WidgetTester t, Widget screen) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, __) => screen),
    ]);
    addTearDown(router.dispose);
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
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    await pump(t, 8);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  DropdownButton<int> weekMenu(WidgetTester t) =>
      t.widget<DropdownButton<int>>(find.byType(DropdownButton<int>));
  List<int?> weeks(WidgetTester t) =>
      [for (final i in weekMenu(t).items!) i.value];

  Future<void> pick(WidgetTester t, String program) async {
    await t.tap(find.text(program).last);
    await pump(t, 3);
  }

  for (final (name, screen) in [
    ('Weekly Review', const WeeklyReviewScreen()),
    ('Continuous Coaching', const ContinuousCoachingScreen()),
  ]) {
    group(name, () {
      testWidgets('a 16-week program offers weeks 1–16', (t) async {
        await open(t, screen);
        await pick(t, 'Sixteen block');
        expect(weeks(t), [for (var i = 1; i <= 16; i++) i],
            reason: 'THE defect: W13–W16 could never be chosen');
        await close(t);
      });

      testWidgets(
          'a 4-week program offers weeks 1–4; a later week chosen '
          'for another program comes back to week 4', (t) async {
        await open(t, screen);
        await pick(t, 'Sixteen block');
        await t.tap(find.byType(DropdownButton<int>));
        await t.pumpAndSettle();
        await t.tap(find.text('W14').last);
        await t.pumpAndSettle();
        expect(weekMenu(t).value, 14, reason: 'premise: W14 chosen');
        await pick(t, 'Four block');
        expect(t.takeException(), isNull);
        expect(weeks(t), [1, 2, 3, 4],
            reason: 'THE defect: W5–W12 were offered for a 4-week program');
        expect(weekMenu(t).value, 4);
        await close(t);
      });

      testWidgets('control: a program with no length offers weeks 1–12',
          (t) async {
        await open(t, screen);
        await pick(t, 'Plain block');
        expect(weeks(t), [for (var i = 1; i <= 12; i++) i]);
        await close(t);
      });
    });
  }
}
