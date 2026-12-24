import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/presentation/observability_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/failing_reads_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// Mission 19 · FL-8 (M18 review_final) · Coaching Observability counted an
// absent migration as a FAILED figure.
//
// platformObservability's certification / intelligence summaries listed a
// key under "failed" whenever the read answered null with an error — and on
// a database without migration 084 / 087 the RPC does not exist, which is an
// error too. So that database showed "Couldn't load 2 figures" (with Try
// again, which can never help) and recorded two failures. M18 left it:
// telling the two apart needed the error code. M19 AW-12 added
// `CustomExerciseService.schemaAbsent`; an absent function is now what it
// is — the figure is unknown ("—"), not a failure. A real failure is still
// counted (pinned by m18_content_tools_failed_reads_test).
//
// MOCKED: as m19_content_center_failed_reads_not_migration_test.
// HOW TO SEE IT FAIL: custom_exercise_service.dart from
// cplus-run/mission19/before_copies/fl8/.

const _uid = '00000000-0000-4000-8000-0000000a1908';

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
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, __) => const ObservabilityScreen()),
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

  Finder kpiValue(String label) => find.descendant(
      of: find
          .ancestor(of: find.text(label), matching: find.byType(Column))
          .first,
      matching: find.byWidgetPredicate((w) => w is Text && w.data != label));
  String valueOf(WidgetTester t, String label) =>
      (t.widget(kpiValue(label).first) as Text).data!;

  testWidgets(
      'a database without 084/087: the summaries are "—", not '
      '"Couldn\'t load 2 figures", and nothing is recorded', (t) async {
    server.rpcErrors
      ..['certification_summary'] = _absent('certification_summary')
      ..['intelligence_stats'] = _absent('intelligence_stats');
    await mount(t);
    expect(valueOf(t, 'EXERCISE CERTIFICATION'), '—');
    expect(valueOf(t, 'INTELLIGENCE PROFILED'), '—');
    expect(find.textContaining("Couldn't load"), findsNothing,
        reason: 'THE defect: an absent migration was a failed figure');
    expect(
        reported.map((f) => f.origin).where(
            (o) => o.startsWith('CustomExerciseService.platformObservability')),
        isEmpty,
        reason: 'THE defect: an absent migration was recorded as a fault');
    await unmount(t);
  });

  testWidgets('control: a refused summary is still counted and recorded',
      (t) async {
    server.rpcErrors
      ..['certification_summary'] = _absent('certification_summary')
      ..['intelligence_stats'] = _refused;
    await mount(t);
    expect(valueOf(t, 'INTELLIGENCE PROFILED'), '—');
    expect(find.text("Couldn't load 1 figure"), findsOneWidget);
    expect(reported.map((f) => f.origin),
        ['CustomExerciseService.platformObservability.intelligence']);
    await unmount(t);
  });
}
