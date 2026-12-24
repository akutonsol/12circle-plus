import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/presentation/observability_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/exercise_content_center_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/failing_reads_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// Mission 18 · AW-12 · the content tools say a failed read, not an answer.
//
//  * Exercise Content Center: a failed library read (exerciseContentStats
//    throws) left the totals at 0, so the page read "LIBRARY CONTENT QUALITY
//    0%", "0 exercises · 0 need content" and the button "Library complete";
//    the only notice was a line in the activity log. It now says "Couldn't
//    load the library stats" with a retry, in place of the figures.
//  * Coaching Observability · Knowledge Health: certificationSummary and
//    intelligenceStats answer null for a failure (and when the RPC answers
//    nothing), and the tiles turned null into "0%", "0 / 0". A summary that is
//    not there is now '—' (P0-FL-50a: unknown, never 0), and a FAILED one is
//    counted in the "Couldn't load N figures" notice like the other figures.
//    (review_final FL-8: an absent migration throws, so it counts as FAILED.)
//
// Harness: custom_exercise_failures_said_test's (FailingReadsPostgrest, the
// role gate passed with an admin profile). RPCs are POSTs, answered 204 (no
// body → null) unless this server is told otherwise. MOCKED. HOW TO SEE IT
// FAIL: exercise_content_center_screen.dart, observability_screen.dart and
// custom_exercise_service.dart from cplus-run/mission18/before_copies/sweepAW/
// (failfirst/m18_aw12_*.log).
//
// Not covered here (M19): the review queues' "Pipeline not migrated" for any
// failure — telling a failure from an absent migration needs the error code.

const _uid = '00000000-0000-4000-8000-0000000a1201';

class _Server extends FailingReadsPostgrest {
  _Server() : super(_uid);
  final rpcAnswers = <String, Object?>{};

  /// M18 · FL-5: each enrichment batch (the edge function) waits on the
  /// next of these, then answers what [onBatch] returns.
  final batchGates = <Completer<void>>[];
  Map<String, Object?> Function(int batch)? onBatch;
  int batches = 0;

  @override
  void reset() {
    super.reset();
    rpcAnswers.clear();
    batchGates.clear();
    onBatch = null;
    batches = 0;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final name = request.url.pathSegments.last;
    if (request.url.path.contains('/functions/v1/enrich-exercise-content')) {
      final n = batches++;
      if (n < batchGates.length) await batchGates[n].future;
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(onBatch!(n)))), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    if (request.method == 'POST' &&
        request.url.path.contains('/rpc/') &&
        rpcAnswers.containsKey(name) &&
        !(modeAppliesTo?.call('POST ${request.url.path}') ?? false)) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(rpcAnswers[name]))), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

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
  });
  tearDown(resetFailureSink);

  Future<void> mount(WidgetTester t, Widget home) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    final router =
        GoRouter(routes: [GoRoute(path: '/', builder: (_, __) => home)]);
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

  group('Exercise Content Center', () {
    testWidgets(
        'a failed library read is said, with a retry — not '
        '"0%" and "Library complete"', (t) async {
      server.failReads['exercises'] = ReadFailure.server;
      await mount(t, const ExerciseContentCenterScreen());
      expect(find.text('Library complete'), findsNothing,
          reason: 'THE defect: a failed read was "Library complete"');
      expect(find.text('0%'), findsNothing,
          reason: 'THE defect: a failed read was a 0% quality score');
      expect(find.text("Couldn't load the library stats"), findsOneWidget);
      // M18 · FT-8: the failure is recorded.
      expect(reported.map((f) => f.origin),
          contains('ExerciseContentCenterScreen.refresh'));

      server.failReads.clear();
      await t.tap(find.text('Try again'));
      await t.pumpAndSettle();
      expect(find.textContaining("Couldn't load"), findsNothing);
      expect(find.text('LIBRARY CONTENT QUALITY'), findsOneWidget);
      await unmount(t);
    });

    // M18 · FL-5: a refresh that fails between enrichment batches must not
    // take the screen's controls away while the run goes on (Stop vanished,
    // and paid AI batches kept being sent).
    testWidgets(
        'a stats read that fails mid-run keeps the run\'s controls (Stop)',
        (t) async {
      server.reads['exercises'] = [
        for (var i = 0; i < 3; i++) {'id': 'e$i'}
      ];
      server
        ..batchGates.addAll([Completer<void>(), Completer<void>()])
        ..onBatch =
            (n) => {'updated': 1, 'failed': 0, 'remaining_stubs': 2 - n};
      await mount(t, const ExerciseContentCenterScreen());
      expect(find.text('Enrich 3 with AI'), findsOneWidget,
          reason: 'premise: three stubs to enrich');

      // The functions client encodes and decodes in an isolate: real time.
      Future<void> until(bool Function() done, String what) async {
        for (var i = 0; i < 200 && !done(); i++) {
          await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)));
          await t.pump();
        }
        expect(done(), isTrue, reason: 'never: $what');
      }

      await t.tap(find.text('Enrich 3 with AI'));
      await until(() => server.batches == 1, 'batch 1 sent');
      // The refresh after batch 1 fails.
      server.failReads['exercises'] = ReadFailure.server;
      server.batchGates[0].complete();
      await until(() => server.batches == 2, 'batch 2 sent');
      for (var i = 0; i < 4; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
      expect(reported.map((f) => f.origin),
          contains('ExerciseContentCenterScreen.refresh'),
          reason: 'premise: the refresh failed');
      expect(find.byIcon(Icons.stop_rounded), findsOneWidget,
          reason: 'THE defect: the failure view replaced the body, Stop '
              'went with it, and the run went on');
      expect(find.text('Enriching…'), findsOneWidget);

      await t.tap(find.byIcon(Icons.stop_rounded));
      server.failReads.clear();
      server.batchGates[1].complete();
      await until(() => find.textContaining('Stopped').evaluate().isNotEmpty,
          'the run says it stopped');
      expect(server.batches, 2, reason: 'Stop stopped the run');
      await unmount(t);
    });

    testWidgets('control: an answered, empty library is a real zero',
        (t) async {
      await mount(t, const ExerciseContentCenterScreen());
      expect(find.textContaining("Couldn't load"), findsNothing);
      expect(find.text('LIBRARY CONTENT QUALITY'), findsOneWidget);
      expect(find.text('Library complete'), findsOneWidget);
      await unmount(t);
    });
  });

  group('Coaching Observability · Knowledge Health', () {
    Finder kpiValue(String label) => find.descendant(
        of: find
            .ancestor(of: find.text(label), matching: find.byType(Column))
            .first,
        matching: find.byWidgetPredicate((w) => w is Text && w.data != label));
    String valueOf(WidgetTester t, String label) =>
        (t.widget(kpiValue(label).first) as Text).data!;

    testWidgets('a FAILED certification read is "—" and counted in the notice',
        (t) async {
      server
        ..mode = WriteMode.serverError
        ..modeAppliesTo = (line) => line.contains('/rpc/certification_summary');
      await mount(t, const ObservabilityScreen());
      expect(valueOf(t, 'EXERCISE CERTIFICATION'), '—',
          reason: 'THE defect: a failed read was "0%"');
      expect(valueOf(t, 'WORKOUT-READY'), '—',
          reason: 'THE defect: a failed read was "0 / 0"');
      expect(find.text("Couldn't load 1 figure"), findsOneWidget);
      // M18 · FT-8: the failure is recorded.
      expect(
          reported.map((f) => f.origin),
          contains(
              'CustomExerciseService.platformObservability.certification'));
      await unmount(t);
    });

    testWidgets('a FAILED intelligence read is "—" and counted in the notice',
        (t) async {
      server
        ..mode = WriteMode.serverError
        ..modeAppliesTo = (line) => line.contains('/rpc/intelligence_stats');
      await mount(t, const ObservabilityScreen());
      expect(valueOf(t, 'INTELLIGENCE PROFILED'), '—',
          reason: 'THE defect: a failed read was "0 / 0"');
      expect(find.text("Couldn't load 1 figure"), findsOneWidget);
      // M18 · FT-8: the failure is recorded.
      expect(reported.map((f) => f.origin),
          contains('CustomExerciseService.platformObservability.intelligence'));
      await unmount(t);
    });

    testWidgets(
        'no summary (null: the RPC answered nothing) is "—" — not 0%, and '
        'not a failure', (t) async {
      await mount(t, const ObservabilityScreen());
      expect(valueOf(t, 'EXERCISE CERTIFICATION'), '—');
      expect(valueOf(t, 'INTELLIGENCE PROFILED'), '—');
      expect(find.textContaining("Couldn't load"), findsNothing);
      // M18 · FT-8: an absent summary is not a failure, so nothing is recorded.
      expect(
          reported.map((f) => f.origin).where((o) =>
              o.startsWith('CustomExerciseService.platformObservability')),
          isEmpty);
      await unmount(t);
    });

    testWidgets('control: answered summaries show their figures', (t) async {
      server.rpcAnswers['certification_summary'] = {
        'total': 10,
        'workout_builder': 4,
      };
      server.rpcAnswers['intelligence_stats'] = {
        'profiled': 3,
        'total_exercises': 10,
      };
      await mount(t, const ObservabilityScreen());
      expect(valueOf(t, 'EXERCISE CERTIFICATION'), '40%');
      expect(valueOf(t, 'WORKOUT-READY'), '4 / 10');
      expect(valueOf(t, 'INTELLIGENCE PROFILED'), '3 / 10');
      expect(find.textContaining("Couldn't load"), findsNothing);
      await unmount(t);
    });
  });
}
