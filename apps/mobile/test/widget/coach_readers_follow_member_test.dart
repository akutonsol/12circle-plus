import 'dart:async';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_hub.dart'
    show checkinSubmitLabel;
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/onboarding/presentation/widgets/intake_complete_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_change_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// R-RM1-04 · the screens that address the coach by name (intake's last page,
// the check-in button, /train's empty state) and the directory's "Find Your
// Coach" banner read `assignedCoachProvider` straight. Riverpod holds the last
// member's coach through the next member's read, so while B's read was pending
// B's intake page said "Anna has your answers…" and B's check-in button said
// "Send to Anna" — A's coach. They now read the owner-tagged
// [ownedAssignedCoachProvider] (through [ownedAssignedCoachStateProvider]).
//
// HOW TO SEE IT FAIL: restore `ref.watch(assignedCoachProvider)` in
// intake_complete_page.dart (or in the label probe below).

const _a = memberA;
const _b = memberB;
const _rel = 'coach_client_relationships';
const _anna = 'Anna has your answers and will have your first week ready by '
    'tomorrow morning.';
const _bea = 'Bea has your answers and will have your first week ready by '
    'tomorrow morning.';
const _neutral = 'We have your answers and will have your first week ready '
    'by tomorrow morning.';

/// The check-in button's label, decided exactly as daily_checkin_screen does.
class _LabelProbe extends ConsumerWidget {
  const _LabelProbe();
  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      Text(checkinSubmitLabel(ref.watch(ownedAssignedCoachStateProvider)));
}

void main() {
  final server = CoachChangeServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.coachOf[_a] = 'c-a';
    server.coachOf[_b] = 'c-b';
    server.profiles['c-a'] = {'id': 'c-a', 'first_name': 'Anna', 'last_name': 'Ames'};
    server.profiles['c-b'] = {'id': 'c-b', 'first_name': 'Bea', 'last_name': 'Burr'};
  });
  tearDown(resetFailureSink);

  bool seen(Finder f) => f.evaluate().isNotEmpty;

  Future<void> frames(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> open(WidgetTester t, Widget child, Finder first) async {
    t.view.physicalSize = const Size(900, 2000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(_a));
    await t.pumpWidget(ProviderScope(child: MaterialApp(home: child)));
    await pumpUntil(t, () => seen(first), what: "A's coach");
  }

  Future<void> close(WidgetTester t) async {
    for (final g in server.gates.values) {
      if (!g.isCompleted) g.complete();
    }
    await frames(t);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
    await t.runAsync(signOut);
  }

  group('intake complete page', () {
    Widget page() => IntakeCompletePage(onGoHome: () {});

    testWidgets("B's read pending: never A's coach, the neutral sentence",
        (t) async {
      await open(t, page(), find.text(_anna));
      server.gates['GET $_rel:$_b'] = Completer();
      await t.runAsync(() => signInAs(_b));
      await pumpUntil(t, () => server.named(_rel, who: _b).isNotEmpty,
          what: "B's read");
      await frames(t);
      expect(find.text(_anna), findsNothing,
          reason: "THE defect: B's intake page named A's coach");
      expect(find.text(_neutral), findsOneWidget);
      server.gates['GET $_rel:$_b']!.complete();
      await pumpUntil(t, () => seen(find.text(_bea)), what: "B's coach");
      await close(t);
    });

    testWidgets("B's read failed: never A's coach; recorded once", (t) async {
      await open(t, page(), find.text(_anna));
      server.failing.add('GET $_rel:$_b');
      await t.runAsync(() => signInAs(_b));
      await pumpUntil(t, () => server.named(_rel, who: _b).isNotEmpty,
          what: "B's read");
      await frames(t, 12);
      expect(find.text(_anna), findsNothing);
      expect(find.text(_neutral), findsOneWidget);
      expect(reported.where((f) => f.origin == 'assignedCoach'), hasLength(1));
      await close(t);
    });

    testWidgets('control: A keeps their coach through a token refresh',
        (t) async {
      await open(t, page(), find.text(_anna));
      await t.runAsync(refreshSession);
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(milliseconds: 30));
        expect(find.text(_anna), findsOneWidget, reason: 'flicker');
      }
      expect(reported, isEmpty);
      await close(t);
    });
  });

  group('check-in button label', () {
    testWidgets("B's read pending: never \"Send to Anna\"", (t) async {
      await open(t, const _LabelProbe(), find.text('Send to Anna'));
      server.gates['GET $_rel:$_b'] = Completer();
      await t.runAsync(() => signInAs(_b));
      await pumpUntil(t, () => server.named(_rel, who: _b).isNotEmpty,
          what: "B's read");
      await frames(t);
      expect(find.text('Send to Anna'), findsNothing,
          reason: "THE defect: B's check-in button was addressed to A's coach");
      expect(find.text('Submit Check-In'), findsOneWidget);
      server.gates['GET $_rel:$_b']!.complete();
      await pumpUntil(t, () => seen(find.text('Send to Bea')), what: "B's coach");
      await close(t);
    });

    testWidgets('A signs out: nothing of A', (t) async {
      await open(t, const _LabelProbe(), find.text('Send to Anna'));
      await t.runAsync(signOut);
      await frames(t);
      expect(find.text('Send to Anna'), findsNothing);
      await close(t);
    });
  });

  // The guard: no screen draws the coach from the unowned provider again.
  // `assignedCoachProvider` may be invalidated anywhere (that is how it is
  // refreshed); it is WATCHED only inside coach_provider.dart, plus one
  // owner-tagged copy on Home (`ownedReadProvider(assignedCoachProvider,
  // origin: 'home.coachCard')`, pinned by rate_coach_keeps_its_owner_test).
  test('no screen watches assignedCoachProvider directly', () {
    final offenders = <String>[];
    final allowed = {
      'lib/features/coach/domain/coach_provider.dart',
      'lib/features/home/presentation/home_screen.dart',
    };
    final watch = RegExp(r'ref\.watch\(\s*assignedCoachProvider\b');
    final copy = RegExp(r'ownedReadProvider\(\s*assignedCoachProvider\b');
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final path = f.path.replaceAll(r'\', '/');
      final src = f.readAsStringSync();
      if (watch.hasMatch(src) && !allowed.contains(path)) offenders.add('$path (watch)');
      if (copy.hasMatch(src) && !allowed.contains(path)) offenders.add('$path (copy)');
    }
    expect(offenders, isEmpty,
        reason: 'read the coach through ownedAssignedCoachProvider or '
            'ownedAssignedCoachStateProvider');
  });
}
