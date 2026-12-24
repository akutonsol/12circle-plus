import 'dart:convert';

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

// Mission 23 · P3 · H-11 · the Content Center's enrichment loops ran up to 80
// batches when every batch failed.
//
// Both loops (Enrich … with AI, AI-enrich full profiles) stopped only on a
// failed call, nothing left, or a batch that did nothing at all
// (updated 0 AND failed 0). A batch whose every item failed (updated 0,
// failed > 0, remaining unchanged) went round again — 80 times, each one a
// paid model call and a full stats re-read. They now also stop when a batch
// enriched nothing and some items failed. A batch that made progress keeps
// the loop going as before.
//
// MOCKED: FailingReadsPostgrest (admin profile through the role gate), a
// library with stubs, graph/intelligence summaries, and scripted answers for
// the enrich-exercise-content / enrich-exercise-intelligence functions.
// HOW TO SEE IT FAIL: remove `|| (r.updated == 0 && r.failed > 0)` from the
// two loops — 80 invocations.

const _uid = '00000000-0000-4000-8000-0000000a2311';

class _Server extends FailingReadsPostgrest {
  _Server() : super(_uid);

  /// Function name → its answers in order; the last one repeats.
  final scripts = <String, List<Map<String, Object?>>>{};
  final invokes = <String, int>{};
  final rpcAnswers = <String, Object?>{};

  @override
  void reset() {
    super.reset();
    scripts.clear();
    invokes.clear();
    rpcAnswers.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final name = request.url.pathSegments.last;
    if (path.contains('/functions/v1/')) {
      final n = invokes[name] = (invokes[name] ?? 0) + 1;
      final script = scripts[name] ?? const [{}];
      return _answer(
          script[n <= script.length ? n - 1 : script.length - 1], request);
    }
    if (request.method == 'POST' &&
        path.contains('/rpc/') &&
        rpcAnswers.containsKey(name)) {
      return _answer(rpcAnswers[name], request);
    }
    return super.send(request);
  }

  http.StreamedResponse _answer(Object? body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  late _Server server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    // Three library rows without instructions: "Enrich 3 with AI".
    server.reads['exercises'] = [
      for (var i = 0; i < 3; i++) {'muscle_group': 'Legs'}
    ];
    server.rpcAnswers['intelligence_stats'] = {
      'exercises': 3,
      'profiled': 0,
      'ai_generated': 0,
      'under_review': 0,
      'approved': 0,
      'draft': 0,
    };
  });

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
  /// waited for in real time (pumpUntil), not with pumpAndSettle — until its
  /// last log line, or until it has clearly gone past [cap] batches.
  Future<void> runUntil(WidgetTester t, String fn, String line, int cap) async {
    await pumpUntil(
        t,
        () =>
            find.textContaining(line).evaluate().isNotEmpty ||
            (server.invokes[fn] ?? 0) > cap,
        what: 'the log line "$line"');
    await t.pump();
  }

  const allFailed = {'updated': 0, 'failed': 15, 'remaining_stubs': 500};
  const allFailedIntel = {'updated': 0, 'failed': 10, 'remaining_drafts': 500};

  group('Enrich … with AI', () {
    const fn = 'enrich-exercise-content';

    testWidgets('a batch where every item failed stops the loop', (t) async {
      server.scripts[fn] = [allFailed];
      await mount(t);
      await t.tap(find.text('Enrich 3 with AI'));
      await runUntil(t, fn, 'Done —', 3);
      expect(server.invokes[fn], 1,
          reason: 'THE defect: the loop ran 80 batches that all failed');
      expect(find.textContaining('15 failed'), findsOneWidget);
      expect(find.textContaining('Done —'), findsOneWidget);
      await unmount(t);
    });

    testWidgets('control: a batch that made progress keeps the loop going',
        (t) async {
      server.scripts[fn] = [
        {'updated': 2, 'failed': 13, 'remaining_stubs': 100},
        {'updated': 4, 'failed': 0, 'remaining_stubs': 96},
        {'updated': 0, 'failed': 0, 'remaining_stubs': 96},
      ];
      await mount(t);
      await t.tap(find.text('Enrich 3 with AI'));
      await runUntil(t, fn, 'Done —', 3);
      expect(server.invokes[fn], 3,
          reason: 'stops only on the batch that did nothing, as before');
      expect(find.textContaining('6 exercises enriched'), findsOneWidget);
      await unmount(t);
    });

    testWidgets('control: nothing left stops after one batch', (t) async {
      server.scripts[fn] = [
        {'updated': 3, 'failed': 0, 'remaining_stubs': 0},
      ];
      await mount(t);
      await t.tap(find.text('Enrich 3 with AI'));
      await runUntil(t, fn, 'Done —', 3);
      expect(server.invokes[fn], 1);
      await unmount(t);
    });
  });

  group('AI-enrich full profiles', () {
    const fn = 'enrich-exercise-intelligence';

    testWidgets('a batch where every item failed stops the loop', (t) async {
      server.scripts[fn] = [allFailedIntel];
      await mount(t);
      await t.tap(find.text('AI-enrich full profiles'));
      await runUntil(t, fn, 'AI knowledge enrichment done', 2);
      expect(server.invokes[fn], 1,
          reason: 'THE defect: the loop ran 80 batches that all failed');
      expect(find.textContaining('10 failed'), findsOneWidget);
      expect(
          find.textContaining('AI knowledge enrichment done'), findsOneWidget);
      await unmount(t);
    });

    testWidgets('control: a batch that made progress keeps the loop going',
        (t) async {
      server.scripts[fn] = [
        {'updated': 1, 'failed': 9, 'remaining_drafts': 100},
        {'updated': 0, 'failed': 0, 'remaining_drafts': 99},
      ];
      await mount(t);
      await t.tap(find.text('AI-enrich full profiles'));
      await runUntil(t, fn, 'AI knowledge enrichment done', 2);
      expect(server.invokes[fn], 2);
      await unmount(t);
    });
  });
}
