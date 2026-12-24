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
import '../support/row_checking_postgrest.dart';

// Mission 26 · W1 · M26-TRI-01 (TRIAGE_M26 §5), the Content Center's part:
// four reads of RPC JSON `as num?` (exercise_content_center_screen.dart):
// the editorial pipeline counts (`exercise_content_stats`, :263), the module
// certification counts and `avg_overall` (`certification_summary`,
// :404-405), and the intelligence layer's counts and `avg_confidence`
// (`intelligence_stats`, :542, :588). A value sent as a string ("7", "high",
// or PostgREST's "NaN" for a non-finite `numeric` average) or any other
// non-number threw a TypeError in build: the whole screen was lost. Each is
// now read with `finiteNumberOrNull` (the NUM-08 / TIDY2 convention): a
// numeric string is its number; anything else is the site's existing value
// for a missing one (a count's 0, the average's 0, the tile's "—"),
// recorded. A JSON number is read exactly as before.
//
// MOCKED: FailingReadsPostgrest (admin profile through the role gate), nine
// library rows, and the four summary RPCs (m23_p3_h08's harness).
// HOW TO SEE IT FAIL: exercise_content_center_screen.dart from
// cplus-run/mission26/impl/W1/before/ (logs/TRI01_before.log).

const _uid = '00000000-0000-4000-8000-0000000a2603';

class _Server extends FailingReadsPostgrest {
  _Server() : super(_uid);

  /// RPC name -> body to answer with.
  final rpcs = <String, Object?>{};

  @override
  void reset() {
    super.reset();
    rpcs.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final name = request.url.pathSegments.last;
    if (request.method == 'POST' &&
        request.url.path.contains('/rpc/') &&
        rpcs.containsKey(name)) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(rpcs[name]))), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

/// The three summaries, every figure read by the sites as [v] (or, when [v]
/// is null, the numbers below).
void _answer(_Server s, [Object? v]) {
  Object? n(num x) => v ?? x;
  s.rpcs
    ..['exercise_content_stats'] = {
      'published': n(7),
      'approved': n(1),
      'under_review': n(2),
      'ai_generated': n(1),
      'needs_revision': n(0),
      'draft': n(4),
      'ai_certified': n(5),
    }
    ..['certification_summary'] = {
      'workout_builder': n(7),
      'program_generator': n(2),
      'avg_overall': n(64.4),
    }
    ..['movement_graph_stats'] = {'nodes': 4, 'edges': 2, 'edges_pending': 0}
    ..['intelligence_stats'] = {
      'profiled': n(5),
      'total_exercises': n(9),
      'engine_ready': n(6),
      'avg_confidence': n(83.2),
      'ai_generated': n(2),
      'under_review': n(1),
      'approved': n(3),
      'draft': n(0),
    };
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
    server.reads['exercises'] = [
      for (var i = 0; i < 9; i++) {'muscle_group': 'Legs'}
    ];
  });
  tearDown(resetFailureSink);

  List<String> notFinite() => [
        for (final f in reported)
          if (f.origin == 'finiteNumberOrNull') f.error.toString()
      ];

  Future<void> mount(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 5000);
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

  /// The value drawn in the intelligence stat tile labelled [label].
  Finder tile(String label, String value) => find.descendant(
      of: find
          .ancestor(of: find.text(label), matching: find.byType(Column))
          .first,
      matching: find.text(value));

  /// The three sections were built.
  void expectSections() {
    expect(find.text('MODULE CERTIFICATION'), findsOneWidget,
        reason: 'the screen was lost (a TypeError in build)');
    expect(find.text('PROGRAMMING INTELLIGENCE'), findsOneWidget);
    expect(find.text('Avg conf'.toUpperCase()), findsOneWidget);
  }

  for (final (name, value) in [
    ('the string "high"', 'high' as Object),
    ('PostgREST\'s "NaN"', 'NaN'),
    ('PostgREST\'s "Infinity"', 'Infinity'),
    ('a bool (true)', true),
  ]) {
    testWidgets(
        'THE defect: summary figures that are $name are the existing missing '
        'values (0, avg 0/100, "—"; recorded); the screen builds', (t) async {
      _answer(server, value);
      await mount(t);
      expect(t.takeException(), isNull,
          reason: 'M26-TRI-01: $value as num? threw in build '
              '(exercise_content_center_screen:263/:404-405/:542/:588)');
      expectSections();
      // The pipeline (:263).
      expect(find.text('Published 0'), findsOneWidget);
      expect(find.text('AI-certified 0'), findsOneWidget);
      // The certification (:404-405).
      expect(find.text('avg 0/100'), findsOneWidget);
      // The intelligence layer (:542, :588).
      expect(find.text('0 / 0'), findsOneWidget, reason: 'Profiled');
      expect(find.text('AI drafted 0'), findsOneWidget);
      expect(tile('AVG CONF', '—'), findsOneWidget);
      expect(tile('ENGINE-READY', '0'), findsOneWidget);
      expect(notFinite(), isNotEmpty);
      expect(notFinite(), everyElement(contains('$value')));
      for (final site in [
        'exercise_content_stats',
        'certification_summary',
        'intelligence_stats.avg_confidence',
      ]) {
        expect(notFinite().where((e) => e.contains(site)), isNotEmpty,
            reason: '$site recorded');
      }
      await unmount(t);
    });
  }

  testWidgets('THE defect: numeric strings are their numbers, nothing recorded',
      (t) async {
    server.rpcs.clear();
    _answer(server);
    // Every figure the sites read as its string ("7", "64.4", …); the graph
    // stats are not one of them.
    for (final rpc in [
      'exercise_content_stats',
      'certification_summary',
      'intelligence_stats'
    ]) {
      final m = server.rpcs[rpc]! as Map<String, Object?>;
      server.rpcs[rpc] = {for (final e in m.entries) e.key: '${e.value}'};
    }
    await mount(t);
    expect(t.takeException(), isNull);
    expectSections();
    expect(find.text('Published 7'), findsOneWidget);
    expect(find.text('Review 3'), findsOneWidget);
    expect(find.text('avg 64/100'), findsOneWidget);
    expect(find.text('7 / 9'), findsOneWidget, reason: 'Workout Builder');
    expect(find.text('5 / 9'), findsOneWidget, reason: 'Profiled');
    expect(find.text('Approved 3'), findsOneWidget);
    expect(tile('AVG CONF', '83'), findsOneWidget);
    expect(tile('ENGINE-READY', '6'), findsOneWidget);
    expect(notFinite(), isEmpty);
    await unmount(t);
  });

  testWidgets('CONTROL: numbers, as before', (t) async {
    _answer(server);
    await mount(t);
    expect(t.takeException(), isNull);
    expectSections();
    expect(find.text('Published 7'), findsOneWidget);
    expect(find.text('Review 3'), findsOneWidget);
    expect(find.text('Draft 4'), findsOneWidget);
    expect(find.text('avg 64/100'), findsOneWidget);
    expect(find.text('7 / 9'), findsOneWidget);
    expect(find.text('5 / 9'), findsOneWidget);
    expect(tile('ENGINE-READY', '6'), findsOneWidget);
    expect(tile('AVG CONF', '83'), findsOneWidget);
    expect(notFinite(), isEmpty);
    await unmount(t);
  });
}
