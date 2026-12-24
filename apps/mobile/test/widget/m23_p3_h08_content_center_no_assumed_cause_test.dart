import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/exercise_content_center_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/failing_reads_postgrest.dart';
import '../support/pump_until.dart';
import '../support/row_checking_postgrest.dart';

// Mission 23 · P3 · H-08 (category-1 part) · the Content Center's activity
// log asserted a cause it did not know.
//
// A failed enrichment batch logged "check ANTHROPIC_API_KEY / deploy of
// enrich-exercise-content" (or "set ANTHROPIC_API_KEY + deploy"), and a
// failed warm-up seed "apply migrations 085 + 088", whatever the failure was
// — a 403 for a content manager the function does not admit read as a
// missing server key. The log now says what could not be done, the house
// next step (`couldntMessage`), and the HTTP status the function answered (a
// server fact); the failure is recorded. The seed keeps its migration line
// only when the database says the function is not there (`schemaAbsent`, as
// the Rebuild buttons since M19 AJ-4). Navigation and the role list are
// untouched (owner scope / H-01).
//
// MOCKED: FailingReadsPostgrest (admin profile through the role gate), a
// library with stubs, graph/intelligence summaries, refusals for the two
// enrichment functions and the seed RPC; the failure sink.
// HOW TO SEE IT FAIL: exercise_content_center_screen.dart from BASE — the
// log says "ANTHROPIC_API_KEY" / "apply migrations 085 + 088".

const _uid = '00000000-0000-4000-8000-0000000a2308';

class _Server extends FailingReadsPostgrest {
  _Server() : super(_uid);

  /// Function name → (status, body) to answer with.
  final functions = <String, (int, Object?)>{};

  /// RPC name → (status, body) to answer with.
  final rpcs = <String, (int, Object?)>{};

  @override
  void reset() {
    super.reset();
    functions.clear();
    rpcs.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final name = request.url.pathSegments.last;
    if (path.contains('/functions/v1/') && functions.containsKey(name)) {
      final (status, body) = functions[name]!;
      return _answer(body, status, request);
    }
    if (request.method == 'POST' &&
        path.contains('/rpc/') &&
        rpcs.containsKey(name)) {
      final (status, body) = rpcs[name]!;
      return _answer(body, status, request);
    }
    return super.send(request);
  }

  http.StreamedResponse _answer(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

const _forbidden = (403, {'error': 'forbidden'});

void main() {
  late _Server server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    // Three library rows without instructions: "Enrich 3 with AI".
    server.reads['exercises'] = [
      for (var i = 0; i < 3; i++) {'muscle_group': 'Legs'}
    ];
    server.rpcs
      ..['movement_graph_stats'] =
          (200, {'nodes': 4, 'edges': 2, 'edges_pending': 0})
      ..['intelligence_stats'] = (200, {'profiled': 0, 'total_exercises': 3});
  });
  tearDown(resetFailureSink);

  Future<void> mount(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 4000);
    addTearDown(t.view.reset);
    final router = GoRouter(routes: [
      GoRoute(
          path: '/', builder: (_, __) => const ExerciseContentCenterScreen()),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'admin'}),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    await t.pumpAndSettle();
  }

  Future<void> unmount(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  /// The functions client answers through real asynchrony, so a run is
  /// waited for in real time (pumpUntil), not with pumpAndSettle.
  Future<void> waitForLog(WidgetTester t, String line) async {
    await pumpUntil(t, () => find.textContaining(line).evaluate().isNotEmpty,
        what: 'the log line "$line"');
    await t.pump();
  }

  List<String> origins() => reported.map((f) => f.origin).toList();

  testWidgets(
      'a refused content batch says what failed and the status, not '
      '"check ANTHROPIC_API_KEY"', (t) async {
    server.functions['enrich-exercise-content'] = _forbidden;
    await mount(t);
    await t.tap(find.text('Enrich 3 with AI'));
    await waitForLog(t, 'Done —');
    expect(find.textContaining('ANTHROPIC_API_KEY'), findsNothing,
        reason: 'THE defect: a 403 was diagnosed as a missing server key');
    expect(find.textContaining('deploy'), findsNothing);
    expect(find.textContaining("Couldn't enrich with AI"), findsOneWidget);
    expect(find.textContaining('(HTTP 403)'), findsOneWidget,
        reason: 'the status the function answered is said');
    expect(origins(), ['ExerciseContentCenterScreen.enrichContent']);
    expect(reported.single.error, isA<FunctionException>());
    await unmount(t);
  });

  testWidgets(
      'a refused profile batch says what failed and the status, not '
      '"set ANTHROPIC_API_KEY + deploy"', (t) async {
    server.functions['enrich-exercise-intelligence'] = _forbidden;
    await mount(t);
    await t.tap(find.text('AI-enrich full profiles'));
    await waitForLog(t, 'AI knowledge enrichment done');
    expect(find.textContaining('ANTHROPIC_API_KEY'), findsNothing,
        reason: 'THE defect: a 403 was diagnosed as a missing server key');
    expect(find.textContaining("Couldn't AI-enrich full profiles"),
        findsOneWidget);
    expect(find.textContaining('(HTTP 403)'), findsOneWidget);
    expect(origins(), ['ExerciseContentCenterScreen.enrichIntelligence']);
    await unmount(t);
  });

  testWidgets(
      'a server error is said with its status too (500 is not a key '
      'problem either)', (t) async {
    server.functions['enrich-exercise-content'] =
        (500, {'error': 'model timeout'});
    await mount(t);
    await t.tap(find.text('Enrich 3 with AI'));
    await waitForLog(t, 'Done —');
    expect(find.textContaining('ANTHROPIC_API_KEY'), findsNothing);
    expect(find.textContaining('(HTTP 500)'), findsOneWidget);
    await unmount(t);
  });

  testWidgets(
      'a refused warm-up seed says it could not seed, not "apply '
      'migrations 085 + 088"', (t) async {
    server.rpcs['seed_warmup_library'] =
        (500, {'code': 'XX000', 'message': 'internal error'});
    await mount(t);
    await t.tap(find.text('Seed warm-up library'));
    await t.pumpAndSettle();
    expect(find.textContaining('apply migrations 085 + 088'), findsNothing,
        reason: 'THE defect: any failure was "apply migrations"');
    expect(
        find.textContaining("Couldn't seed warm-up library"), findsOneWidget);
    expect(origins(), ['ExerciseContentCenterScreen.seedWarmup']);
    await unmount(t);
  });

  testWidgets(
      'control: a database without the seed function keeps the migration '
      'line, and nothing is recorded', (t) async {
    server.rpcs['seed_warmup_library'] = (
      404,
      {
        'code': 'PGRST202',
        'message':
            'Could not find the function public.seed_warmup_library in the '
                'schema cache'
      }
    );
    await mount(t);
    await t.tap(find.text('Seed warm-up library'));
    await t.pumpAndSettle();
    expect(find.textContaining('apply migrations 085 + 088'), findsOneWidget);
    expect(reported, isEmpty, reason: 'an absent migration is not a fault');
    await unmount(t);
  });

  testWidgets('control: a batch that answers keeps its progress line',
      (t) async {
    server.functions['enrich-exercise-content'] =
        (200, {'updated': 3, 'failed': 0, 'remaining_stubs': 0});
    await mount(t);
    await t.tap(find.text('Enrich 3 with AI'));
    await waitForLog(t, 'Done —');
    expect(find.textContaining('Batch 1: +3 enriched'), findsOneWidget);
    expect(find.textContaining("Couldn't"), findsNothing);
    expect(reported, isEmpty);
    await unmount(t);
  });
}
