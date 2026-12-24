import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 25 · W2 · I4A-11 (item4/REVIEW_I4_ASYNC.md, Findings table).
//
// Each intake progress save writes the step (phase 1) and then the answers,
// which carry `onboarding_step` too (phase 2). Saves were not chained: the
// next step's save started at once while the previous one was still in
// flight. Two writes of the same row in flight at once may be APPLIED in
// either order (two requests, two connections), and the last one applied
// is what is stored. When the earlier save's phase 2 — `onboarding_step` of
// the step the member has already left — is applied after the next save's,
// the member resumes one step back.
//
// REPRODUCED here, deterministically: the fake applies a write when it
// ARRIVES and holds the earlier save's phase 2 "in transit"; the member moves
// on; the hold is released. Before the fix the next save was sent while the
// earlier one was in flight, was applied first, and the stored step went
// back to 0.
//
// Now a member's saves run one after another, in the order they were asked
// for (the `WorkoutService._setSaves` / `_snapshotSaves` pattern): the next
// save starts once the one before it has answered, so it is applied after
// it. A save asked for by a member who has since left is not sent for the
// next one. Nothing a member sees changes.
//
// HOW TO SEE IT FAIL: intake_flow_screen.dart from
// cplus-run/mission25/impl/W2/before/.

const _uid = '00000000-0000-4000-8000-0000000f1094';

/// Applies each user_profiles PATCH to [stored] when it ARRIVES. A PATCH that
/// matches [holdIf] (once) arrives only when [transit] completes.
class _InTransit extends RowCheckingPostgrest {
  _InTransit() : super(_uid);

  /// The stored row's `onboarding_step`, as the writes left it.
  int? stored;

  /// Every `onboarding_step` sent, in the order SENT.
  final sent = <int>[];

  /// Every `onboarding_step` applied, in the order APPLIED.
  final applied = <int>[];

  bool Function(Map<String, dynamic> body)? holdIf;
  Completer<void>? transit;

  @override
  void reset() {
    super.reset();
    stored = null;
    sent.clear();
    applied.clear();
    holdIf = null;
    transit = null;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    Object? step;
    if (request.method == 'PATCH' &&
        request.url.path.endsWith('/user_profiles') &&
        request is http.Request) {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      step = body['onboarding_step'];
      if (step is int) {
        sent.add(step);
        final hold = holdIf;
        if (hold != null && hold(body)) {
          holdIf = null;
          await transit!.future; // in transit: not arrived yet
        }
      }
    }
    // Arrived: applied unless the server refuses it.
    final response = await super.send(request);
    if (step is int && response.statusCode < 300) {
      applied.add(step);
      stored = step;
    }
    return response;
  }
}

void main() {
  late _InTransit server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _InTransit();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.reads['user_profiles'] = {
      'id': _uid,
      'onboarding_step': 0,
      'first_name': 'Ana',
      'last_name': 'Lee',
    };
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(430, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const ProviderScope(
      child: MaterialApp(home: IntakeFlowScreen()),
    ));
    await settle(tester);
    expect(find.text('Get Started'), findsWidgets, reason: 'premise: step 0');
  }

  /// One `_saveProgress`, as the app losing focus fires it.
  Future<void> background(WidgetTester tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await settle(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    Supabase.instance.client.auth.stopAutoRefresh();
    await settle(tester);
  }

  /// Phase 2 (the answers): a step PATCH carrying more than the two
  /// phase-1 columns.
  bool phase2(Map<String, dynamic> body) => body.keys
      .any((k) => k != 'onboarding_step' && k != 'onboarding_complete');

  testWidgets(
      'THE defect: step 0\'s save is still in flight when the member moves '
      'to step 1 — step 1\'s save must wait for it; the stored step is 1',
      (tester) async {
    await open(tester);
    server
      ..holdIf = phase2
      ..transit = Completer<void>();
    await background(tester); // step 0's save: phase 1 lands, phase 2 held
    expect(server.sent, [0, 0], reason: 'premise: phase 2 of step 0 is sent');
    expect(server.applied, [0], reason: 'premise: and is still in transit');

    await tester.tap(find.text('Get Started').first);
    await settle(tester);
    final sentWhileInFlight = [...server.sent];

    server.transit!.complete();
    await settle(tester);
    await settle(tester);
    // The outcome first (the reorder itself), then its cause.
    expect(server.applied.last, 1,
        reason: 'THE defect: step 0\'s answers landed last (applied: '
            '${server.applied})');
    expect(server.stored, 1,
        reason: 'THE defect: the member would resume one step back');
    expect(sentWhileInFlight, [0, 0],
        reason: 'THE defect: step 1\'s save was sent while step 0\'s was '
            'still in flight (sent: $sentWhileInFlight)');
    expect(server.sent, [0, 0, 1, 1],
        reason: 'both saves, whole, in the order asked for');
    expect(reported, isEmpty);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets(
      'CONTROL: nothing in flight — the next save is sent at once, as before',
      (tester) async {
    await open(tester);
    await background(tester);
    expect(server.sent, [0, 0]);
    await tester.tap(find.text('Get Started').first);
    await settle(tester);
    expect(server.sent, [0, 0, 1, 1]);
    expect(server.stored, 1);
    expect(reported, isEmpty);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets(
      'CONTROL: a failed save does not stop the next one — it is sent, and '
      'stored, after the failed one has answered', (tester) async {
    await open(tester);
    server
      ..mode = WriteMode.serverError
      ..modeAppliesTo = ((w) => w.contains('"onboarding_step":0'))
      ..holdIf = phase2
      ..transit = Completer<void>();
    await background(tester);
    await tester.tap(find.text('Get Started').first);
    await settle(tester);
    // M25 · FIX6 · M25-FIN-11(c): what the title says, pinned: the next save
    // is not sent while the failed one is still out.
    expect(server.sent, [0, 0],
        reason: 'step 1 was sent before the failed save had answered');
    server.transit!.complete();
    await settle(tester);
    await settle(tester);
    expect(server.sent, [0, 0, 1, 1]);
    expect(server.stored, 1);
    expect(reported.map((f) => f.origin),
        containsAll(['intake.saveProgress.step', 'intake.saveProgress.data']),
        reason: 'premise: step 0\'s save failed and was recorded');
    await tester.pump(const Duration(seconds: 7));
  });
}
