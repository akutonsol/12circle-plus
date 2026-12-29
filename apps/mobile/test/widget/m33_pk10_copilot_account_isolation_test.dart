import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/coach_copilot_screen.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart'
    show openClientPagesProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart'
    show settleNoFrame, settleReal, switchNoFrame;
import '../support/pump_until.dart';
import '../support/two_coach_postgrest.dart';
import '../support/two_member_postgrest.dart' show TwoMemberPostgrest;

// Mission 33 · PK-10: Coach Copilot account isolation (from the PK-9 reviews).
//
// Item A (security P2, P0-FL-59f class; m33_pk9_sec.out finding 2): the
// Copilot watches `clientAssessmentProvider(<selected client>)` but never
// registered that client in `openClientPagesProvider` the way
// client_detail_screen.dart does. When coach A switches to coach B, Riverpod
// re-runs what is still watched BEFORE the Copilot's next build drops the
// watch; `readAsClientPageOwner` admits any uid for an unregistered client, so
// `get_client_assessment` went out as B for A's selection (a false
// notActiveCoach report, or an access-log row for a view B never opened).
// Fix: the selected client is registered for the screen's member on select,
// closed on reselect, reset, gate shut and dispose.
//
// Item B (lead mutant pk9_m9 survived): `if (!stillSignedIn(owner)) return;`
// right after `assignProgram` had no test. Without it, "Assigned to <A's
// client> ✓" was set on the screen after A had switched to B.
//
// Harness: the real auth client and the two-coach fake
// (support/two_coach_postgrest.dart); the Copilot hosted under the real
// AccountScope (as the app, main.dart) and under a bare ProviderContainer (as
// PK-9's harness). MOCKED.
// HOW TO SEE IT FAIL: item A, drop `_register(...)` from the chip's select();
// item B, drop the `stillSignedIn(owner)` line after `assignProgram`.

const _jordan = 'cl-9'; // A's client (and, in item A, B's too)
const _riley = 'cl-7'; // B's own client (item B)
const _assessA = 'POST rpc/get_client_assessment:$memberA';
const _assessB = 'POST rpc/get_client_assessment:$memberB';
const _assign = 'POST workout_program_assignments:$memberA';

Map<String, Object?> _assessment(String id) => {
      'client_id': id,
      'has_assessment': true,
      'fitness_goal': 'lose_fat',
      'experience_level': 'Beginner',
      'training_location': 'home',
      'has_injuries': false,
      'injury_locations': '',
    };

/// The two-coach fake, plus the engine's answer (an object, not rows).
class _Server extends TwoCoachPostgrest {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/rpc/generate_workout')) {
      calls.add('POST rpc/generate_workout:${TwoMemberPostgrest.who(request)}');
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({
            'selected': [
              {'name': 'Goblet squat', 'score': 80, 'pattern': 'squat'},
            ],
            'trace': [],
          }))),
          200,
          request: request,
          headers: {'content-type': 'application/json'});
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
    await initTwoMemberSupabase(server);
  });

  void seedCoach(String who, List<(String id, String first, String last)> cs) {
    server
      ..seed('coach_client_relationships', who, [
        for (final c in cs)
          {'client_id': c.$1, 'coach_id': who, 'status': 'active'}
      ])
      ..seed('user_profiles', who, [
        for (final c in cs) {'id': c.$1, 'first_name': c.$2, 'last_name': c.$3}
      ])
      ..seed('rpc/get_client_assessment', who,
          [for (final c in cs) _assessment(c.$1)]);
  }

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  final overrides = <Override>[
    tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    // The role gate: whoever is signed in is a coach.
    currentUserProfileProvider.overrideWith((ref) async {
      final u = ref.watch(currentUserProvider);
      return u == null ? null : {'id': u.id, 'role': 'coach'};
    }),
  ];

  bool seen(Finder f) => f.evaluate().isNotEmpty;

  void tall(WidgetTester t) {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
  }

  Future<void> frames(WidgetTester t, [int n = 6]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> select(WidgetTester t, String name) async {
    await t.tap(find.text(name));
    await frames(t);
    await pumpUntil(t, () => seen(find.text('Generate recommendation')),
        what: '$name selected');
  }

  Future<void> unmount(WidgetTester t, [ProviderContainer? c]) async {
    await t.pumpWidget(const SizedBox());
    c?.dispose();
    await t.pump(const Duration(seconds: 6));
  }

  /// A bare container hosting the Copilot (PK-9's harness).
  Future<ProviderContainer> mountBare(WidgetTester t) async {
    tall(t);
    final c = ProviderContainer(overrides: overrides);
    c.listen(currentUserProvider, (_, __) {});
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: CoachCopilotScreen())));
    await pumpUntil(t, () => seen(find.text('Jordan Test')),
        what: "A's Copilot roster");
    await frames(t);
    return c;
  }

  group('item A: the selected client is registered for its coach', () {
    setUp(() {
      seedCoach(memberA, [(_jordan, 'Jordan', 'Test'), ('cl-8', 'Sam', 'Two')]);
      // The edge case security named: B is ALSO cl-9's active coach, so a
      // stray read as B would be answered (and logged server-side).
      seedCoach(memberB, [(_jordan, 'Jordan', 'Test')]);
    });

    testWidgets(
        'under AccountScope (the app): A -> B with A\'s client selected sends '
        'no assessment read as B', (t) async {
      tall(t);
      await t.pumpWidget(AccountScope(
          overrides: overrides,
          child: const MaterialApp(home: CoachCopilotScreen())));
      await settleReal(t);
      await pumpUntil(t, () => seen(find.text('Jordan Test')),
          what: "A's Copilot roster");
      await select(t, 'Jordan Test');
      await pumpUntil(t, () => server.count(_assessA) == 1,
          what: "premise: A's own assessment read");

      await switchNoFrame(t, memberB);
      await settleNoFrame(t);
      await settleReal(t, rounds: 10);

      expect(server.count(_assessB), 0,
          reason: "THE defect (PK-10 A): A's selection was read as B");
      expect(server.count(_assessA), 1, reason: 'A read once, while A');
      expect(seen(find.text('Generate recommendation')), isFalse,
          reason: "B's screen starts with nothing selected");
      expect(reported.where((f) => f.origin.startsWith('clientAssessment')),
          isEmpty, reason: 'no false notActiveCoach report');
      await unmount(t);
    });

    testWidgets(
        "bare container (PK-9's harness): A -> B with no frame sends no "
        'assessment read as B, and no false report', (t) async {
      final c = await mountBare(t);
      await select(t, 'Jordan Test');
      await pumpUntil(t, () => server.count(_assessA) == 1,
          what: "premise: A's own assessment read");

      await switchNoFrame(t, memberB);
      await settleNoFrame(t);
      await pumpUntil(t, () => c.read(currentUserProvider)?.id == memberB,
          what: 'signed in: B');
      await frames(t, 10);
      await settleReal(t, rounds: 6);

      expect(server.count(_assessB), 0,
          reason: "THE defect (PK-10 A): A's selection was read as B");
      expect(seen(find.text('Generate recommendation')), isFalse,
          reason: "B's screen starts with nothing selected");
      expect(reported.where((f) => f.origin.startsWith('clientAssessment')),
          isEmpty, reason: 'no false notActiveCoach report');
      final pages = c.read(openClientPagesProvider);
      expect(pages.admits(_jordan, memberB), isTrue,
          // M34 · EB: here the gate SHUT first (B's role not read yet), and
          // that path closed it; the reset path is the next test's.
          reason: "the gate-shut path closed A's registration");

      // Control: B opening the same client for B reads it once, as B.
      await select(t, 'Jordan Test');
      await pumpUntil(t, () => server.count(_assessB) == 1,
          what: "B's own assessment read");
      await frames(t, 6);
      await settleReal(t);
      expect(server.count(_assessB), 1, reason: "B's own selection, once");
      expect(pages.admits(_jordan, memberA), isFalse,
          reason: 'registered for B now');
      expect(find.textContaining("Couldn't load"), findsNothing);
      await unmount(t, c);
    });

    // M34 · EB (PK-10 lead mutant m8 survived: `_unregister()` dropped from
    // `_resetForMember`): A -> B admitted DIRECTLY, the gate never shut in
    // between, so only the reset can close A's registration. B's role is read
    // off-frame before any frame, then one pump admits B and runs the reset.
    testWidgets(
        'bare container: A -> B admitted with no shut build, the reset closes '
        "A's registration", (t) async {
      final c = await mountBare(t);
      await select(t, 'Jordan Test');
      final pages = c.read(openClientPagesProvider);
      expect(pages.admits(_jordan, 'someone-else'), isFalse,
          reason: 'premise: registered for A');

      await switchNoFrame(t, memberB);
      // No frame yet: B's role is read off-frame, so the next build finds it
      // confirmed and admits B directly (no shut build in between).
      c.read(currentUserProfileProvider);
      await settleNoFrame(t);
      expect(c.read(currentUserProfileProvider).valueOrNull?['id'], memberB,
          reason: "premise: B's coach row is read before any frame");
      await t.pump();

      expect(pages.admits(_jordan, 'someone-else'), isTrue,
          reason: "THE guard (PK-10 m8): admitting B reset the screen, and the "
              "reset closed A's registration");
      expect(seen(find.text('Generate recommendation')), isFalse,
          reason: "B's screen starts with nothing selected");
      await unmount(t, c);
    });

    testWidgets(
        'registration: for the member, moved on reselect, closed on dispose',
        (t) async {
      final c = await mountBare(t);
      final pages = c.read(openClientPagesProvider);
      expect(pages.admits(_jordan, memberB), isTrue, reason: 'premise');

      await select(t, 'Jordan Test');
      expect(pages.admits(_jordan, memberA), isTrue);
      expect(pages.admits(_jordan, memberB), isFalse,
          reason: 'cl-9 is registered as open for A');

      await select(t, 'Sam Two');
      expect(pages.admits(_jordan, memberB), isTrue,
          reason: 'reselect closes the previous client');
      expect(pages.admits('cl-8', memberB), isFalse,
          reason: 'and registers the new one for A');

      // Reselecting the same client keeps exactly one registration.
      await select(t, 'Sam Two');
      expect(pages.admits('cl-8', memberB), isFalse);

      await t.pumpWidget(const SizedBox());
      await t.pump();
      expect(pages.admits('cl-8', memberB), isTrue,
          reason: 'dispose closes the selection');
      expect(pages.admits(_jordan, memberB), isTrue);
      await unmount(t, c);
    });

    testWidgets('sign-out closes the selection (gate shut)', (t) async {
      final c = await mountBare(t);
      await select(t, 'Jordan Test');
      final pages = c.read(openClientPagesProvider);
      expect(pages.admits(_jordan, memberB), isFalse, reason: 'premise');
      await t.runAsync(signOut);
      await pumpUntil(t, () => c.read(currentUserProvider) == null,
          what: 'signed out');
      await frames(t, 6);
      expect(pages.admits(_jordan, memberB), isTrue,
          reason: 'nobody watches it now: closed');
      expect(server.calls.where((k) => k.endsWith(':anon') &&
          k.contains('get_client_assessment')), isEmpty);
      await unmount(t, c);
    });
  });

  group("item B: A's assignment answer never lands on B's screen", () {
    late ProviderContainer c;

    setUp(() {
      seedCoach(memberA, [(_jordan, 'Jordan', 'Test')]);
      seedCoach(memberB, [(_riley, 'Riley', 'Other')]);
    });

    /// A's recommendation for Jordan, ready to approve.
    Future<void> generate(WidgetTester t) async {
      c = await mountBare(t);
      await select(t, 'Jordan Test');
      await t.tap(find.text('Generate recommendation'));
      await pumpUntil(t, () => seen(find.text('Approve & assign')),
          what: 'a recommendation to approve');
      await frames(t, 2);
    }

    Future<void> approve(WidgetTester t) async {
      await t.ensureVisible(find.text('Approve & assign'));
      await t.tap(find.text('Approve & assign'));
      await pumpUntil(t, () => server.count(_assign) == 1,
          what: 'premise: the assignment is out');
    }

    /// What B wrote of A's assignment: anything but B's own outlook read
    /// (`predict_client` is a POST RPC the fake logs as a write).
    Iterable<CoachWrite> bWrites() => server.writes.where(
        (w) => w.who == memberB && !w.path.endsWith('/rpc/predict_client'));

    void neverA() {
      expect(find.textContaining('Assigned to'), findsNothing,
          reason: "THE guard (pk9_m9): A's success landed on B's screen");
      expect(find.textContaining('Jordan'), findsNothing,
          reason: "A's client is never named on B's screen");
    }

    testWidgets(
        'held, A -> B with no frame, released with no frame: nothing of A\'s '
        "on B's screen", (t) async {
      await generate(t);
      final held = Completer<void>();
      server.holds[_assign] = held;
      await approve(t);

      await switchNoFrame(t, memberB);
      held.complete();
      await settleNoFrame(t);
      await pumpUntil(t, () => seen(find.text('Riley Other')),
          what: "B's roster");
      await frames(t, 10);

      neverA();
      expect(bWrites(), isEmpty,
          reason: 'nothing written as B');
      await unmount(t, c);
    });

    testWidgets(
        'held, A -> B with no frame, B selects their own client, then '
        "released: B's screen never says \"Assigned to\" or names Jordan",
        (t) async {
      await generate(t);
      final held = Completer<void>();
      server.holds[_assign] = held;
      await approve(t);

      await switchNoFrame(t, memberB);
      await pumpUntil(t, () => seen(find.text('Riley Other')),
          what: "B's roster");
      await select(t, 'Riley Other');
      neverA(); // premise

      held.complete();
      await settleReal(t);
      await frames(t, 10);

      neverA();
      expect(seen(find.text('Riley Other')), isTrue,
          reason: "premise: B's screen, B's client");
      expect(bWrites(), isEmpty,
          reason: 'nothing written as B');
      await unmount(t, c);
    });

    testWidgets('control: without a switch the status shows', (t) async {
      await generate(t);
      final held = Completer<void>();
      server.holds[_assign] = held;
      await approve(t);
      held.complete();
      await pumpUntil(t, () => seen(find.text('Assigned to Jordan ✓')),
          what: 'the assignment saved');
      await unmount(t, c);
    });
  });
}
