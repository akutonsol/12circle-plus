import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/exercise_content_center_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/failing_reads_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// Mission 19 · core sweep AJ-4 · Content Center said "apply migration
// 083/085/087" for ANY failed read, and hid the review-queue entry.
//
// contentPipelineStats, certificationSummary, movementGraphStats and
// intelligenceStats answer null for any failure, and the screen read null as
// "not migrated": a timeout or a 500 told an admin to apply migrations that
// are applied, offered Rebuild as the cure, removed the way into the review
// queue, and recorded nothing. The Rebuild logs said "apply migration
// 085/087" for any failure too. Now the migration banner is kept for what it
// is for (the database says the function is not there — M19 AW-12's
// `schemaAbsent`); any other failure is recorded and said per section with
// Try again, the Review Queue entry stays, and a failed Rebuild says it
// could not rebuild.
//
// MOCKED: as m18_content_tools_failed_reads_test (FailingReadsPostgrest,
// the role gate passed with an admin profile), plus per-RPC error answers.
// HOW TO SEE IT FAIL: exercise_content_center_screen.dart from
// cplus-run/mission19/before_copies/aj4/.

const _uid = '00000000-0000-4000-8000-0000000a1904';

class _Server extends FailingReadsPostgrest {
  _Server() : super(_uid);

  /// RPC name → (status, body) to answer with.
  final rpcErrors = <String, (int, Map<String, Object?>)>{};
  final rpcAnswers = <String, Object?>{};

  @override
  void reset() {
    super.reset();
    rpcErrors.clear();
    rpcAnswers.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final name = request.url.pathSegments.last;
    if (request.method == 'POST' && request.url.path.contains('/rpc/')) {
      final err = rpcErrors[name];
      if (err != null) return _answer(err.$2, err.$1, request);
      if (rpcAnswers.containsKey(name)) {
        return _answer(rpcAnswers[name], 200, request);
      }
    }
    return super.send(request);
  }

  http.StreamedResponse _answer(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

const _refused = (500, {'code': 'XX000', 'message': 'internal error'});
(int, Map<String, Object?>) _absent(String fn) => (
      404,
      {
        'code': 'PGRST202',
        'message': 'Could not find the function public.$fn in the schema cache'
      }
    );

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

  Future<void> mount(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 4000);
    addTearDown(t.view.reset);
    final router = GoRouter(routes: [
      GoRoute(
          path: '/', builder: (_, __) => const ExerciseContentCenterScreen()),
      GoRoute(
          path: '/content-review',
          builder: (_, __) => const Scaffold(body: Text('QUEUE SCREEN'))),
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

  testWidgets(
      'failed section reads are said and recorded, not "apply migration"; '
      'the Review Queue entry stays', (t) async {
    server.rpcErrors
      ..['exercise_content_stats'] = _refused
      ..['certification_summary'] = _refused
      ..['movement_graph_stats'] = _refused
      ..['intelligence_stats'] = _refused;
    await mount(t);
    expect(find.textContaining('apply migration'), findsNothing,
        reason: 'THE defect: a failed read said a migration is absent');
    expect(find.textContaining('Editorial pipeline off'), findsNothing);
    expect(find.textContaining('Graph offline'), findsNothing);
    expect(find.textContaining('Intelligence layer offline'), findsNothing);
    for (final what in [
      'the editorial pipeline',
      'the certification summary',
      'the movement graph',
      'the intelligence layer',
    ]) {
      expect(find.text("Couldn't load $what"), findsOneWidget, reason: what);
    }
    expect(find.byType(SectionLoadFailure), findsNWidgets(4));
    expect(reported.where((f) => f.error is PostgrestException), hasLength(4),
        reason: 'THE defect: recorded nowhere');
    expect(find.text('Review Queue'), findsOneWidget,
        reason: 'THE defect: the way into the queue was removed');
    await t.tap(find.text('Review Queue'));
    await t.pumpAndSettle();
    expect(find.text('QUEUE SCREEN'), findsOneWidget);
    await unmount(t);
  });

  testWidgets('Try again reads the sections again', (t) async {
    server.rpcErrors['movement_graph_stats'] = _refused;
    await mount(t);
    expect(find.text("Couldn't load the movement graph"), findsOneWidget);
    server.rpcErrors.clear();
    server.rpcAnswers['movement_graph_stats'] = {
      'nodes': 7,
      'edges': 9,
      'edges_pending': 0
    };
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(find.text("Couldn't load the movement graph"), findsNothing);
    expect(find.text('7'), findsOneWidget);
    await unmount(t);
  });

  testWidgets('control: a database without the functions keeps its banners',
      (t) async {
    server.rpcErrors
      ..['exercise_content_stats'] = _absent('exercise_content_stats')
      ..['movement_graph_stats'] = _absent('movement_graph_stats')
      ..['intelligence_stats'] = _absent('intelligence_stats');
    await mount(t);
    expect(find.textContaining('apply migration 083'), findsOneWidget);
    expect(find.textContaining('apply migration 085'), findsOneWidget);
    expect(find.textContaining('apply migration 087'), findsOneWidget);
    expect(find.byType(SectionLoadFailure), findsNothing);
    expect(reported.where((f) => f.error is PostgrestException), isEmpty,
        reason: 'an absent migration is not a fault');
    await unmount(t);
  });

  testWidgets(
      'a failed Rebuild says it could not rebuild; an absent one keeps '
      'the migration line', (t) async {
    server.rpcErrors['rebuild_movement_graph'] = _refused;
    await mount(t);
    await t.tap(find.text('Rebuild').first);
    await t.pumpAndSettle();
    expect(find.textContaining("Couldn't rebuild the movement graph"),
        findsOneWidget,
        reason: 'THE defect: "apply migration 085" for any failure');
    expect(find.textContaining('Graph rebuild failed — apply migration 085'),
        findsNothing);
    expect(reported.where((f) => f.error is PostgrestException), hasLength(1));
    server.rpcErrors['rebuild_movement_graph'] =
        _absent('rebuild_movement_graph');
    await t.tap(find.text('Rebuild').first);
    await t.pumpAndSettle();
    expect(find.textContaining('Graph rebuild failed — apply migration 085'),
        findsOneWidget);
    await unmount(t);
  });
}
