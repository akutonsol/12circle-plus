import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/continuous_coaching_screen.dart';
import 'package:circle_fitness/features/coach/presentation/weekly_review_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 19 · core sweep AJ-2 · a failed read of the coach's programs was
// not caught.
//
// Weekly Review and Continuous Coaching read the coach's programs once the
// role gate opens. When that read failed, nothing caught it: Continuous
// Coaching kept its spinner for ever, Weekly Review said "PROGRAM: none" as
// if the coach had no programs, and neither recorded the failure. Both now
// say "Couldn't load your programs" with Try again, record it once, and a
// successful retry shows the programs.
//
// MOCKED: as m19_coach_week_menu_follows_program_test, plus a read of
// `workout_programs` that answers 500 while [_FailingPrograms.failing].
// HOW TO SEE IT FAIL: weekly_review_screen.dart and
// continuous_coaching_screen.dart from cplus-run/mission19/before_copies/aj2/.

const _uid = '00000000-0000-4000-8000-0000000a1902';

class _FailingPrograms extends RowCheckingPostgrest {
  _FailingPrograms(super.uid);
  bool failing = false;
  int programReads = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method == 'GET' &&
        request.url.path.endsWith('/workout_programs')) {
      programReads++;
      if (failing) {
        return http.StreamedResponse(
            Stream.value('{"message":"refused","code":"XX000"}'.codeUnits), 500,
            request: request,
            headers: const {'content-type': 'application/json'});
      }
    }
    return super.send(request);
  }
}

void main() {
  final server = _FailingPrograms(_uid);
  final failures = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    server
      ..failing = true
      ..programReads = 0;
    server.reads['workout_programs'] = [
      {'id': 'p1', 'name': 'Base block', 'coach_id': _uid},
    ];
    failures.clear();
    setFailureSink(failures.add);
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

  for (final (name, screen) in [
    ('Weekly Review', const WeeklyReviewScreen()),
    ('Continuous Coaching', const ContinuousCoachingScreen()),
  ]) {
    group(name, () {
      testWidgets(
          'a failed read says so, records it once, and is not '
          '"no programs"', (t) async {
        await open(t, screen);
        expect(server.programReads, 1);
        expect(find.text("Couldn't load your programs"), findsOneWidget,
            reason: 'THE defect: a spinner for ever, or "none"');
        expect(find.text('Try again'), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing,
            reason: 'the spinner stops');
        expect(find.text('PROGRAM: none'), findsNothing,
            reason: 'a failed read is not "the coach has no programs"');
        expect(find.text('No programs yet — build one in Program Builder.'),
            findsNothing);
        final mine =
            failures.where((f) => f.error is PostgrestException).toList();
        expect(mine, hasLength(1), reason: 'recorded once');
        await close(t);
      });

      testWidgets('Try again reads again and shows the programs', (t) async {
        await open(t, screen);
        server.failing = false;
        await t.tap(find.text('Try again'));
        await pump(t, 4);
        expect(server.programReads, 2);
        expect(find.text("Couldn't load your programs"), findsNothing);
        expect(find.text('Base block'), findsOneWidget);
        await close(t);
      });
    });
  }
}
