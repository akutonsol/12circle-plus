import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/package_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/row_checking_postgrest.dart';

// Mission 25 · W3 · COMBINED-C-3, the client_detail_screen.dart part
// (REVIEW_M24_COMBINED Findings C-3).
//
// On the coach's client page (Progress, weight trend) a weigh-in whose
// `weight_kg` is not a finite number is left out of the trend and recorded
// (M24 · M23-NF-04, FX · N4-1), but the record named only
// `weight_logs.weight_kg` — not WHICH weigh-in. It now carries the row id, as
// the M22 label convention does (`table.column <row id>`). The read is
// `select()` (coach_ecosystem_provider.dart), so `id` is already there: no
// request changes.
//
// The `user_profiles.*` labels on this page are NOT given the client's id
// (PD-A24: whether a record may carry a user id is the owner's). Pinned
// below, so a later change to them is a decision, not a drift.
//
// Harness: the real page, its reads overridden (as m24_nf04 group 2).
// MOCKED. HOW TO SEE IT FAIL: client_detail_screen.dart from
// cplus-run/mission25/impl/W3/before/ (logs/C-3_before.log).

const _uid = '00000000-0000-4000-8000-0000000c3a3c';
const _clientId = '00000000-0000-4000-8000-00000000c3c3';

void main() {
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  setUp(() {
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// The distinct records made while the page was drawn.
  Set<String> records() => {for (final f in reported) '${f.error}'};

  Future<void> openProgress(WidgetTester t, Map<String, dynamic> detail) async {
    await t.binding.setSurfaceSize(const Size(600, 3200));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final router = GoRouter(
      initialLocation: '/client',
      routes: [
        GoRoute(
          path: '/client',
          builder: (_, __) => const ClientDetailScreen(
              clientId: _clientId, clientName: 'Jordan', owner: _uid),
        ),
      ],
    );
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        clientDetailProvider(_clientId).overrideWith((ref) async => {
              'id': _clientId,
              'first_name': 'Jordan',
              'last_name': 'Test',
              'role': 'client',
              ...detail,
            }),
        clientHasPaidPlanProvider(_clientId).overrideWith((ref) async => true),
        clientScheduleProvider(_clientId).overrideWith((ref) async => null),
        clientScoreProvider(_clientId).overrideWith((ref) async => null),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    await t.tap(find.text('Progress'));
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  }

  testWidgets('THE defect: the unreadable weigh-in is recorded WITH its row id',
      (t) async {
    await openProgress(t, {
      'weight_logs': [
        // Newest first, as clientDetailProvider reads them.
        {
          'id': 'w-bad',
          'weight_kg': 'NaN',
          'logged_at': '2026-03-08T12:00:00Z'
        },
        {'id': 'w-ok1', 'weight_kg': 82.0, 'logged_at': '2026-03-01T12:00:00Z'},
        {'id': 'w-ok2', 'weight_kg': 83.0, 'logged_at': '2026-02-22T12:00:00Z'},
      ],
    });
    expect(t.takeException(), isNull);
    expect(find.text('WEIGHT TREND'), findsOneWidget,
        reason: 'premise: the weight trend is drawn');
    expect(records(),
        {'Bad state: weight_logs.weight_kg w-bad is not a finite number: NaN'},
        reason: 'THE defect: "weight_logs.weight_kg is not a finite number" '
            '— no row');
    await close(t);
  });

  testWidgets('control: readable weigh-ins record nothing', (t) async {
    await openProgress(t, {
      'weight_logs': [
        {'id': 'w-1', 'weight_kg': 80.0, 'logged_at': '2026-03-08T12:00:00Z'},
        {'id': 'w-2', 'weight_kg': 82.0, 'logged_at': '2026-03-01T12:00:00Z'},
      ],
    });
    expect(find.text('WEIGHT TREND'), findsOneWidget, reason: 'premise');
    expect(records(), isEmpty);
    await close(t);
  });

  testWidgets(
      "PIN (PD-A24): a user_profiles label is NOT given the client's id",
      (t) async {
    await openProgress(t, {
      'weight_kg': 'NaN',
      'weight_goal_kg': 'Infinity',
      'weight_logs': [],
    });
    expect(records(), isNotEmpty, reason: 'premise: the NaN was read');
    expect(
        records(),
        everyElement(anyOf(
            'Bad state: user_profiles.weight_kg is not a finite number: NaN',
            'Bad state: user_profiles.weight_goal_kg is not a finite number: '
                'Infinity')));
    expect(records().where((r) => r.contains(_clientId)), isEmpty);
    await close(t);
  });
}
