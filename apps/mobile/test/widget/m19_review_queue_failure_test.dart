import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/content_review_queue_screen.dart';
import 'package:circle_fitness/features/exercise_database/presentation/intelligence_review_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 19 · AW-12 (review queues) · a failed read is not "not migrated".
//
// `reviewQueue` and `intelligenceReviewQueue` answered null for ANY failure,
// and both screens took null to mean the database lacks the pipeline:
// offline, a timeout or a refused call read "Pipeline not migrated — Apply
// migration 083…" (Review Queue) or "Apply migration 091…" (Knowledge
// Review), told an admin to run a migration that is applied, recorded
// nothing, and gave no way to try again.
//
// Now the banner is kept for what it is for — PostgREST/Postgres saying the
// column, table or function is not there (42703, 42P01, 42883, PGRST202,
// PGRST204, PGRST205) — and any other failure is recorded and shown as the
// house "Couldn't load the review queue" card with Try again.
//
// MOCKED: a fake PostgREST answering the two queue reads by mode; an admin's
// confirmed profile; the failure sink.
// HOW TO SEE IT FAIL: the three files in
// cplus-run/mission19/before_copies/aw12/.

enum _Q { ok, absent, failing }

class _Server extends http.BaseClient {
  _Q mode = _Q.ok;
  int queueReads = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final queue = path.endsWith('/rest/v1/exercises') ||
        path.endsWith('/rpc/intelligence_review_queue');
    if (!queue) return _json([], 200, request);
    queueReads++;
    switch (mode) {
      case _Q.ok:
        return _json([], 200, request);
      case _Q.absent:
        return path.contains('/rpc/')
            ? _json({
                'code': 'PGRST202',
                'message': 'Could not find the function '
                    'public.intelligence_review_queue(p_limit) in the schema '
                    'cache',
              }, 404, request)
            : _json({
                'code': '42703',
                'message': 'column exercises.content_status does not exist',
              }, 400, request);
      case _Q.failing:
        return _json(
            {'code': 'XX000', 'message': 'internal error'}, 500, request);
    }
  }

  http.StreamedResponse _json(Object body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

final _admin = User(
  id: '00000000-0000-4000-8000-0000000019aa',
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  createdAt: '2026-11-01T00:00:00Z',
);

class _Screen {
  const _Screen(this.title, this.build, this.banner, this.empty, this.origin);
  final String title;
  final Widget Function() build;
  final String banner;
  final String empty;
  final String origin;
}

final _screens = [
  _Screen(
      'Review Queue',
      () => const ContentReviewQueueScreen(),
      'Pipeline not migrated',
      'Nothing awaiting review',
      'CustomExerciseService.reviewQueue'),
  _Screen(
      'Knowledge Review',
      () => const IntelligenceReviewScreen(),
      'Apply migration 091 to enable per-attribute knowledge review.',
      'No profiles awaiting review',
      'CustomExerciseService.intelligenceReviewQueue'),
];

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: const FlutterAuthClientOptions(
          localStorage: EmptyLocalStorage(), detectSessionInUri: false),
      debug: false,
    );
  });

  setUp(() {
    server
      ..mode = _Q.ok
      ..queueReads = 0;
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t, _Screen s) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWith((ref) => _admin),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _admin.id, 'role': 'admin'}),
      ],
      child: MaterialApp(home: s.build()),
    ));
    await settle(t);
    expect(
        find.descendant(of: find.byType(AppBar), matching: find.text(s.title)),
        findsOneWidget,
        reason: 'premise: past the role gate');
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  for (final s in _screens) {
    group(s.title, () {
      testWidgets('a failed read says it could not load, with Try again',
          (t) async {
        server.mode = _Q.failing;
        await open(t, s);
        expect(find.text(s.banner), findsNothing,
            reason: 'THE defect: a failed read said the migration is absent');
        expect(find.textContaining('migration'), findsNothing);
        expect(find.byType(SectionLoadFailure), findsOneWidget,
            reason: 'THE defect: no word of a failure, no way to try again');
        expect(find.textContaining("Couldn't load the review queue"),
            findsOneWidget);
        expect(reported.map((f) => f.origin), contains(s.origin),
            reason: 'THE defect: the failure was recorded nowhere');
        // Try again, now answered: the queue.
        server.mode = _Q.ok;
        await t.tap(find.text('Try again'));
        await settle(t);
        expect(find.byType(SectionLoadFailure), findsNothing);
        expect(find.text(s.empty), findsOneWidget);
        await close(t);
      });

      testWidgets('control: a database without the pipeline keeps its banner',
          (t) async {
        server.mode = _Q.absent;
        await open(t, s);
        expect(find.text(s.banner), findsOneWidget);
        expect(find.byType(SectionLoadFailure), findsNothing);
        expect(reported, isEmpty, reason: 'an absent migration is not a fault');
        await close(t);
      });

      testWidgets('control: an empty queue reads as before', (t) async {
        await open(t, s);
        expect(find.text(s.empty), findsOneWidget);
        expect(find.byType(SectionLoadFailure), findsNothing);
        expect(find.text(s.banner), findsNothing);
        await close(t);
      });
    });
  }
}
