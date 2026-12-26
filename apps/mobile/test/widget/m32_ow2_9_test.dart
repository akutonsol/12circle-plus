import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/presentation/choose_package_screen.dart';
import 'package:circle_fitness/features/coach/presentation/coach_packages_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · OW-2 · sweep_sec finding #9 (marked uncertain): confirm first.
//
// (a) coach_packages_screen.dart `_edit`: the editor's save lands in the
//     gap, it pops `true`, and the opener runs
//     `ref.invalidate(myPackagesProvider)` on the old container. Does that
//     send a read of the packages with B's token?
// (b) choose_package_screen.dart `_seedDays`: the schedule read, then the
//     onboarding-days read, with no check between. Does the second read go
//     out as B?
//
// RESULT (logs eng_ow2_before_all.*, on 58e9fac's lib):
// (a) NOT reproduced: no read of the packages went out as B once the save
//     landed (the test passed on the old code). Kept as a guard; no lib
//     change for it.
// (b) reproduced (one onboarding-days read as B) and fixed:
//     `_seedDays` now asks `stoppedFor(owner, …)` between the two reads.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope).
// No frame is drawn between the switch and the answer.
// HOW TO SEE (b) FAIL: choose_package_screen.dart at 58e9fac.

bool _packagesRead(Sent s) =>
    s.method == 'GET' &&
    s.table == 'coach_packages' &&
    !s.query.contains('coach_id=eq.c1');

bool _onboardingDays(Sent s) =>
    s.method == 'GET' &&
    s.table == 'user_profiles' &&
    s.query.contains('training_days_per_week');

void main() {
  final server = LandedServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB])
        {'id': u, 'role': 'coach', 'training_days_per_week': 3},
    ];
    server.tables['coach_packages'] = [
      {
        'id': 'pk-1',
        'coach_id': memberA,
        'type': 'monthly',
        'name': 'Basic Plan',
        'price': 99,
        'sessions': 0,
        'description': '',
        'active': true,
      },
      {
        'id': 'pk-c1',
        'coach_id': 'c1',
        'type': 'monthly',
        'name': 'Paid Plan',
        'price': 99,
        'sessions': 0,
        'description': '',
        'active': true,
      },
    ];
    server.tables['client_schedules'] = [];
  });
  tearDown(resetFailureSink);

  final pages = <String, Widget Function()>{
    'packages': () => const CoachPackagesScreen(),
    'choose': () =>
        const ChoosePackageScreen(coachId: 'c1', coachName: 'Avery'),
  };

  Future<void> releaseNoFrame(WidgetTester t, HeldWrite w) async {
    w.gate.complete();
    for (var i = 0; i < 400 && !w.answered; i++) {
      await settleNoFrame(t, rounds: 1);
    }
    expect(w.answered, isTrue, reason: 'premise: it was answered');
    await settleNoFrame(t, rounds: 20);
  }

  int byB(bool Function(Sent) match) =>
      server.log.where((s) => s.who == memberB && match(s)).length;

  testWidgets(
      '(a) Edit › Save package lands after B signed in, no frame: is the '
      'package list read as B?', (t) async {
    await mountLanded(t, pages);
    await openPage(t, 'packages');
    await pumpUntil(t, () => find.text('Basic Plan').evaluate().isNotEmpty,
        what: 'the package list');
    await t.tap(find.byIcon(Icons.more_horiz).first);
    await settleReal(t);
    await t.tap(find.text('Edit').last);
    await settleReal(t);
    final w = holdA(server, 'PATCH', 'coach_packages');
    final save = find.text('Save package');
    await t.ensureVisible(save);
    await t.tap(save);
    await pumpUntil(t, () => w.out, what: 'the save is out');
    await switchNoFrame(t, memberB);
    expect(Supabase.instance.client.auth.currentUser?.id, memberB);
    final beforeRelease = byB(_packagesRead);
    await releaseNoFrame(t, w);
    final afterRelease = byB(_packagesRead);
    expect(afterRelease, beforeRelease,
        reason: 'reads of coach_packages as B: $beforeRelease after the '
            'switch alone, $afterRelease once the save landed '
            '(${server.log.where((s) => s.who == memberB).toList()})');
    await settleReal(t);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      '(b) Choose Package: B signs in while the schedule read is out, no '
      'frame: is the onboarding-days read sent as B?', (t) async {
    await mountLanded(t, pages);
    final w = holdA(server, 'GET', 'client_schedules');
    await t.tap(find.text('open choose'));
    await pumpUntil(t, () => w.out, what: 'the schedule read is out');
    await switchNoFrame(t, memberB);
    expect(Supabase.instance.client.auth.currentUser?.id, memberB);
    await releaseNoFrame(t, w);
    expect(byB(_onboardingDays), 0,
        reason: "A's screen read the onboarding days with B's token "
            '(${server.log.where((s) => s.who == memberB).toList()})');
    await settleReal(t);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  // OW-2 fix round 1 (UX finding 2): the stop returned with `_seedLoading`
  // set and the days unread. Under AccountScope A -> B -> A remounts the
  // screen on the next frame; with no AccountScope (no frame while B is in)
  // the same State is kept for A, and "Loading your training schedule" spun
  // for good with Save paused. Now the next build reads the schedule again
  // for whoever is signed in. HOW TO SEE IT FAIL: drop the `_seedLoading` /
  // `_seedStarted` reset in the stop.
  testWidgets(
      '(b) A -> B -> A, no frame while B is in, no AccountScope (the same '
      'State kept): the schedule is read again as A and the days are offered',
      (t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 4000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(ProviderScope(child: LandedApp(pages: pages)));
    await settleReal(t);
    final w = holdA(server, 'GET', 'client_schedules');
    await t.tap(find.text('open choose'));
    await pumpUntil(t, () => w.out, what: 'the schedule read is out');
    await settleReal(t); // the route is in (the read is still held)
    final screen = t.state(find.byType(ChoosePackageScreen));
    await switchNoFrame(t, memberB);
    await releaseNoFrame(t, w);
    expect(
        reported.any((f) =>
            f.origin == 'ChoosePackageScreen._seedDays' &&
            '${f.error}'.contains('the signed-in account changed')),
        isTrue,
        reason: 'premise: stopped while B was in');
    await switchNoFrame(t, memberA);
    await settleReal(t, rounds: 12);
    expect(identical(t.state(find.byType(ChoosePackageScreen)), screen), isTrue,
        reason: 'premise: the same State, not a new screen');
    expect(find.textContaining('We pre-filled this from your onboarding'),
        findsOneWidget,
        reason: 'UX finding 2: "Loading your training schedule" spun for good');
    expect(
        server.log.where((s) =>
            s.who == memberA && s.method == 'GET' && s.table == 'client_schedules'),
        hasLength(2),
        reason: 'the schedule read again, as A');
    expect(server.log.where((s) => s.who == memberA && _onboardingDays(s)),
        hasLength(1));
    expect(byB(_onboardingDays), 0);
    expect(
        server.log.where((s) => s.who == memberB && s.table == 'client_schedules'),
        isEmpty);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      '(b) control: no switch, no frame: the onboarding days are read as A '
      'once the empty schedule answers', (t) async {
    await mountLanded(t, pages);
    final w = holdA(server, 'GET', 'client_schedules');
    await t.tap(find.text('open choose'));
    await pumpUntil(t, () => w.out, what: 'the schedule read is out');
    await releaseNoFrame(t, w);
    expect(
        server.log.where((s) => s.who == memberA && _onboardingDays(s)),
        hasLength(1));
    expect(byB(_onboardingDays), 0);
    await settleReal(t);
    await unmountLanded(t);
  });
}
