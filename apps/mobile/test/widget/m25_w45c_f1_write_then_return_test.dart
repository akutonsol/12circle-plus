import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/pump_until.dart';
import '../support/two_coach_postgrest.dart';

// Mission 25 · W45c · F1 (REVIEW_W45b F1): the coach's client page, the Set
// Nutrition Targets sheet's write, and a return to the app ≥ 50 minutes after
// the page's photos were signed (W5's PS-I4-14 re-read, W45b's B1 keep).
//
// W45b keeps the page when a re-read that the RETURN asked for fails. A
// re-read that the WRITE asked for could be taken for the return's, so when
// it failed the page kept the PRE-WRITE data with no error: the sheet had
// closed as a success, and the page still said "No nutrition plan assigned
// yet". On W5 and BASE it said "Could not load this client", and does again.
//
//  (a) the same rebuild: the return asked first, and the write's re-read
//      landed before that rebuild ran (riverpod 2.6.1 coalesces the two:
//      `invalidateSelf` returns early while a rebuild is pending);
//  (b) the write's re-read was still out across the background.
//
// Nothing new is said. Time comes from `localNow()` (`localDayClock`).
// Harness: coach_client_sheets_follow_signin_test.dart's page on the real
// provider, over support/two_coach_postgrest.dart. MOCKED.
// HOW TO SEE IT FAIL: coach_ecosystem_provider.dart and
// client_detail_screen.dart from cplus-run/mission25/impl/W45c/before/
// (logs/F1_widget_before.log).

const _client = 'cl-w45c-w';
const _gallerySign = 'POST g1.jpg:$memberA';
const _weights = 'GET weight_logs:$memberA';
const _rpc = 'POST rpc/assign_nutrition_plan:$memberA';
const _notify = 'POST notifications:$memberA';
const _dead = 'Could not load this client';

void main() {
  late TwoCoachPostgrest server;
  late ProviderContainer c;
  final reported = <AppFailure>[];
  var now = DateTime(2026, 12, 10, 9);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = TwoCoachPostgrest();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    now = DateTime(2026, 12, 10, 9);
    localDayClock = () => now;
    server
      ..seed('user_profiles', memberA, [
        {'id': _client, 'first_name': 'Alma', 'last_name': 'Stone'}
      ])
      ..seed('subscriptions', memberA, [
        {'id': 's-1'}
      ])
      ..seed('progress_photo_logs', memberA, [
        {
          'id': 'p1',
          'user_id': _client,
          'storage_path': '$_client/g1.jpg',
          'logged_at': '2026-12-09T08:00:00Z',
        }
      ]);
    server.photos.add('$_client/g1.jpg');
    await signInAs(memberA);
  });
  tearDown(() {
    localDayClock = DateTime.now;
    resetFailureSink();
  });

  final page = clientDetailProvider(_client);

  Future<void> frames(WidgetTester tester, [int n = 6]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  bool seen(Finder f) => f.evaluate().isNotEmpty;

  Future<void> open(WidgetTester tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 4600);
    addTearDown(tester.view.reset);
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    ]);
    c.listen(currentUserProvider, (_, __) {});
    await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(
            home: ClientDetailScreen(
                clientId: _client, clientName: 'Alma Stone', owner: memberA))));
    await pumpUntil(
        tester,
        () =>
            c.read(page).hasValue &&
            seen(find.text('Set Nutrition Targets')) &&
            server.count(_gallerySign) == 1,
        what: "A's client page");
    await frames(tester);
    expect(c.read(page).requireValue['nutrition_plan'], isNull,
        reason: 'premise: "No nutrition plan assigned yet"');
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    c.dispose();
    await tester.pump(const Duration(seconds: 5));
  }

  /// Opens the sheet and fills it; Save is the caller's.
  Future<void> fillSheet(WidgetTester tester) async {
    await tester.tap(find
        .ancestor(
            of: find.text('Set Nutrition Targets').last,
            matching: find.byType(GestureDetector))
        .first);
    await pumpUntil(
        tester,
        () =>
            seen(find.text('Save Nutrition Plan')) &&
            !seen(find.text('Loading the current plan…')),
        what: 'the sheet, loaded');
    await frames(tester); // the sheet's entrance (fake time)
    final fields = find.descendant(
        of: find.byType(BottomSheet), matching: find.byType(TextField));
    for (final (i, v) in const [
      (0, '2100'),
      (1, '150'),
      (2, '200'),
      (3, '70')
    ]) {
      await tester.enterText(fields.at(i), v);
    }
    await tester.pump();
  }

  /// The write landed: the client now has an active nutrition plan.
  void planAssigned() => server.seed('client_nutrition_plans', memberA, [
        {
          'client_id': _client,
          'is_active': true,
          'calories_target': 2100,
          'protein_g': 150,
          'carbs_g': 200,
          'fat_g': 70,
        }
      ]);

  void away(WidgetTester tester) {
    for (final s in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(s);
    }
  }

  /// Back in the foreground [after] later; no frame is pumped.
  void back(WidgetTester tester, Duration after) {
    now = now.add(after);
    for (final s in const [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(s);
    }
    // supabase_flutter restarts gotrue's auto-refresh ticker on resume;
    // inside the fake clock it would outlive the test (as
    // m25_w2_ps14_progress_photos_resign_test.dart).
    Supabase.instance.client.auth.stopAutoRefresh();
  }

  testWidgets(
      '(a) the write\'s re-read lands in the return\'s rebuild and fails: '
      'the error, not the pre-write page', (tester) async {
    await open(tester);
    await fillSheet(tester);
    final hold = server.holds[_notify] = Completer<void>();
    await tester.tap(find.text('Save Nutrition Plan'));
    await pumpUntil(tester, () => server.count(_notify) == 1,
        what: 'premise: the plan is saved, its notice is out');
    expect(server.count(_rpc), 1);
    planAssigned();
    server.fails.add(_weights);
    // The return asks for a re-read, whose rebuild waits for the next frame;
    // the write's re-read is asked for before that frame.
    away(tester);
    back(tester, const Duration(minutes: 70));
    hold.complete();
    await tester.pump();
    await pumpUntil(tester, () => server.count(_weights) >= 2,
        what: 'premise: the page is read again, and fails');
    await frames(tester, 10);
    expect(server.count(_gallerySign), 2,
        reason: 'premise: ONE re-read for both (the same rebuild)');
    expect(seen(find.text('Nutrition plan saved!')), isTrue,
        reason: 'premise: the sheet closed as a success');
    expect(c.read(page).hasError, isTrue,
        reason: 'THE defect: the PRE-WRITE page was kept with no error '
            '("No nutrition plan assigned yet" after "Nutrition plan saved!")');
    expect(find.text(_dead), findsOneWidget,
        reason: 'as on W5 and BASE: "$_dead"');
    await unmount(tester);
  });

  testWidgets(
      '(b) the write\'s re-read is out across the background, and the '
      'return\'s fails: the error, not the pre-write page', (tester) async {
    await open(tester);
    await fillSheet(tester);
    final hold = server.holds[_weights] = Completer<void>();
    await tester.tap(find.text('Save Nutrition Plan'));
    await pumpUntil(tester, () => server.count(_rpc) == 1,
        what: 'premise: the plan is saved');
    planAssigned();
    await pumpUntil(tester, () => server.count(_weights) == 2,
        what: "premise: the write's re-read is out, past its signing");
    expect(server.count(_gallerySign), 2);
    server.fails.add(_weights);
    away(tester);
    back(tester, const Duration(minutes: 70));
    await pumpUntil(tester, () => server.count(_weights) == 3,
        what: 'premise: the return asked for a re-read too');
    hold.complete();
    await pumpUntil(tester, () => !c.read(page).isLoading,
        what: 'the page settled');
    await frames(tester, 10);
    expect(c.read(page).hasError, isTrue,
        reason: 'THE defect: the PRE-WRITE page was kept with no error');
    expect(find.text(_dead), findsOneWidget);
    await unmount(tester);
  });

  testWidgets(
      'control: after a write, a later return\'s failed re-read keeps the '
      'page, with the plan (W45b B1)', (tester) async {
    await open(tester);
    await fillSheet(tester);
    await tester.tap(find.text('Save Nutrition Plan'));
    await pumpUntil(tester, () => server.count(_rpc) == 1,
        what: 'premise: the plan is saved');
    planAssigned();
    await pumpUntil(
        tester,
        () =>
            server.count(_gallerySign) == 2 &&
            !c.read(page).isLoading &&
            c.read(page).requireValue['nutrition_plan'] != null,
        what: "premise: the write's re-read shows the plan");
    await frames(tester);
    server.fails.add(_weights);
    away(tester);
    back(tester, const Duration(minutes: 70));
    await pumpUntil(tester, () => server.count(_gallerySign) == 3,
        what: 'premise: the return reads the page again');
    await pumpUntil(tester, () => !c.read(page).isLoading,
        what: 'the page settled');
    await frames(tester, 10);
    expect(c.read(page).hasError, isFalse,
        reason: "the write's mark is spent on the write's own re-read");
    expect(c.read(page).requireValue['nutrition_plan'], isNotNull);
    expect(find.text(_dead), findsNothing);
    await unmount(tester);
  });
}
