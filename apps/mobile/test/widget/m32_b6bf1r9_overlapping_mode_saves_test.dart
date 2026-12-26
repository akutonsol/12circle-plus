import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/coaching_mode/domain/coaching_mode_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/settings/presentation/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import '../support/member_switch_server.dart';

// Mission 32 · B6BF1-R9 (REVIEW_B6B_F1 §B6BF1-R9): two coaching-mode saves
// overlap. `setMode` rolled a failure back to the state IT saw when it
// started, whatever happened meanwhile:
//  - OVERLAP: save H (prev P) is out, a newer save X starts (prev = H's
//    optimistic mode). H fails -> the row shows P although X is newer and
//    still out; X lands and nothing sets the state again: the row is stale.
//  - MIRROR: H fails (X newer), then X fails -> X rolls back to ITS prev,
//    H's optimistic mode, which never saved; the database still has P.
//  - REVERSED ANSWERS: X lands first, then H fails -> the row shows P,
//    although the database has X.
//
// Invariant: once every save has settled, the row shows the mode the database
// was last confirmed to hold (the loaded one, then each confirmed write in
// start order). While a newer save is out, an older save's answer leaves that
// newer save's optimistic mode on screen. Every failure still throws.
//
// MOCKED: support/member_switch_server.dart (real auth), plus a gate per
// coaching-mode PATCH so each save is answered on its own, in any order.
// HOW TO SEE IT FAIL: coaching_mode_provider.dart at c953e46 (logs
// eng_r9_ff_before.*): OVERLAP, MIRROR, REVERSED and the Settings-row test
// fail; the controls pass on both.

/// Holds each coaching-mode write until the test answers it (true: saved,
/// false: refused with a 500), in whatever order the test chooses.
class _GatedServer extends MemberSwitchServer {
  final gates = <Completer<bool>>[];

  /// While true, the notifier's coaching-mode read (`_load`'s SELECT) waits
  /// for [loadGate]; it then answers from [rows] as usual.
  bool gateLoad = false;
  Completer<void>? loadGate;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (gateLoad &&
        request.method == 'GET' &&
        request.url.path.endsWith('/user_profiles') &&
        request.url.queryParameters['select'] == 'coaching_mode') {
      final gate = loadGate = Completer<void>();
      await gate.future;
    }
    if (request.method == 'PATCH' &&
        request.url.path.endsWith('/user_profiles') &&
        request is http.Request &&
        request.body.contains('coaching_mode')) {
      final gate = Completer<bool>();
      gates.add(gate);
      if (!await gate.future) {
        return http.StreamedResponse(
            Stream.value(utf8.encode(
                jsonEncode({'message': 'refused', 'code': 'XX000'}))),
            500,
            request: request,
            headers: {'content-type': 'application/json'});
      }
    }
    return super.send(request);
  }

  @override
  void reset() {
    super.reset();
    for (final g in gates) {
      if (!g.isCompleted) g.complete(false);
    }
    gates.clear();
    gateLoad = false;
    if (loadGate?.isCompleted == false) loadGate!.complete();
    loadGate = null;
  }
}

void main() {
  final server = _GatedServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {
            'id': memberA,
            'role': 'client',
            'first_name': 'Ana',
            'last_name': 'Lee',
            'coaching_mode': 'coach_guided', // P
          }
        ],
      },
      'coach_client_relationships': {
        memberA: [
          {'id': 'rel', 'coach_id': 'coach-a', 'status': 'active'}
        ],
      },
      'public_profiles': {
        memberA: [
          {'id': 'coach-a', 'first_name': 'Avery', 'last_name': 'Stone'}
        ],
      },
    });
  });
  tearDown(resetFailureSink);

  Future<void> until(bool Function() done, [String what = '']) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    if (!done()) fail('timed out waiting for $what');
  }

  Future<void> drain() =>
      Future<void>.delayed(const Duration(milliseconds: 40));

  /// A container with the notifier listened to and its mode loaded (P).
  Future<(ProviderContainer, CoachingModeNotifier)> loaded() async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    c.listen(coachingModeNotifierProvider, (_, __) {});
    await until(() => c.read(coachingModeNotifierProvider).hasValue, 'load');
    expect(c.read(coachingModeNotifierProvider).value,
        CoachingMode.coachGuided,
        reason: 'premise: P is loaded');
    return (c, c.read(coachingModeNotifierProvider.notifier));
  }

  /// Starts a save; its outcome is kept (null: saved, else the error).
  Future<Object?> start(CoachingModeNotifier n, CoachingMode m) =>
      n.setMode(m).then<Object?>((_) => null, onError: (Object e) => e);

  Future<void> out(int n) => until(() => server.gates.length == n, '$n out');

  CoachingMode? shown(ProviderContainer c) {
    final s = c.read(coachingModeNotifierProvider);
    return s.hasError ? null : s.value;
  }

  group('B6BF1-R9 · overlapping coaching-mode saves', () {
    test('OVERLAP: older H fails while newer X is out -> X stays shown, and '
        'is shown after X lands', () async {
      final (c, n) = await loaded();
      final h = start(n, CoachingMode.selfGuided);
      await out(1);
      final x = start(n, CoachingMode.aiGuided);
      await out(2);
      expect(shown(c), CoachingMode.aiGuided, reason: 'premise: X optimistic');

      server.gates[0].complete(false); // H refused
      expect(await h, isA<PostgrestException>(), reason: 'H still throws');
      await drain();
      expect(shown(c), CoachingMode.aiGuided,
          reason: 'an older failure must not overwrite a newer save in flight');

      server.gates[1].complete(true); // X lands
      expect(await x, isNull);
      await drain();
      expect(shown(c), CoachingMode.aiGuided,
          reason: 'X saved: the row shows what the database holds');
    });

    test('MIRROR: H fails, then X fails -> the row shows P, the saved mode, '
        'not H\'s never-saved optimistic mode', () async {
      final (c, n) = await loaded();
      final h = start(n, CoachingMode.selfGuided);
      await out(1);
      final x = start(n, CoachingMode.aiGuided);
      await out(2);

      server.gates[0].complete(false);
      expect(await h, isA<PostgrestException>());
      server.gates[1].complete(false);
      expect(await x, isA<PostgrestException>(), reason: 'X still throws');
      await drain();
      expect(shown(c), CoachingMode.coachGuided,
          reason: 'neither save landed: the database still has P');
    });

    test('REVERSED ANSWERS: X lands first, then H fails -> X stays shown',
        () async {
      final (c, n) = await loaded();
      final h = start(n, CoachingMode.selfGuided);
      await out(1);
      final x = start(n, CoachingMode.aiGuided);
      await out(2);

      server.gates[1].complete(true);
      expect(await x, isNull);
      server.gates[0].complete(false);
      expect(await h, isA<PostgrestException>());
      await drain();
      expect(shown(c), CoachingMode.aiGuided,
          reason: 'the database has X; H\'s failure changed nothing');
    });

    test('CONTROL: a lone failed save rolls back to P and throws', () async {
      final (c, n) = await loaded();
      final h = start(n, CoachingMode.aiGuided);
      await out(1);
      expect(shown(c), CoachingMode.aiGuided, reason: 'optimistic');
      server.gates[0].complete(false);
      expect(await h, isA<PostgrestException>());
      await drain();
      expect(shown(c), CoachingMode.coachGuided);
    });

    test('CONTROL: H lands, then X fails -> H (the saved mode) is shown',
        () async {
      final (c, n) = await loaded();
      final h = start(n, CoachingMode.selfGuided);
      await out(1);
      final x = start(n, CoachingMode.aiGuided);
      await out(2);
      server.gates[0].complete(true);
      expect(await h, isNull);
      expect(shown(c), CoachingMode.aiGuided,
          reason: 'X is newer and still out: its mode stays shown');
      server.gates[1].complete(false);
      expect(await x, isA<PostgrestException>());
      await drain();
      expect(shown(c), CoachingMode.selfGuided);
    });

    test('CONTROL: X fails while H is out, then H lands -> H is shown',
        () async {
      final (c, n) = await loaded();
      final h = start(n, CoachingMode.selfGuided);
      await out(1);
      final x = start(n, CoachingMode.aiGuided);
      await out(2);
      server.gates[1].complete(false);
      expect(await x, isA<PostgrestException>());
      server.gates[0].complete(true);
      expect(await h, isNull);
      await drain();
      expect(shown(c), CoachingMode.selfGuided);
    });

    // RECORDS TODAY'S BEHAVIOUR ONLY; it does not say this is correct. Which
    // save the row shows when two saves BOTH succeed and their answers arrive
    // in reverse start order is an open owner question (WSC spec §C.5,
    // "whether precedence governs the shown row"). The base code (c953e46)
    // shows X here too, so this pins only "unchanged from base". The fake
    // server does not store PATCHes, so this checks no data: the database may
    // well hold H (applied last). Re-decide this assertion when C.5 is ruled.
    test('CURRENT (undecided, owner C.5): X lands, then the older H lands '
        'late -> X (started last) is shown, as on base', () async {
      final (c, n) = await loaded();
      final h = start(n, CoachingMode.selfGuided);
      await out(1);
      final x = start(n, CoachingMode.aiGuided);
      await out(2);
      server.gates[1].complete(true);
      expect(await x, isNull);
      server.gates[0].complete(true);
      expect(await h, isNull);
      await drain();
      expect(shown(c), CoachingMode.aiGuided);
    });

    // A second shape for the success-path state set and for `_out` cleanup on
    // failure. Answer order: the NEWEST fails first, the MIDDLE lands, the
    // OLDEST fails. (A shape where the newest LANDS cannot need a state set:
    // the newest save's optimistic mode is on screen until it is answered,
    // since no older answer may touch the row while it is out. And the oldest
    // landing after a newer success is the undecided C.5 case, avoided here.)
    test('THREE SAVES: newest C fails, middle B lands, oldest A fails -> P, '
        'then B, then still B', () async {
      final (c, n) = await loaded();
      final a = start(n, CoachingMode.aiGuided);
      await out(1);
      final b = start(n, CoachingMode.selfGuided);
      await out(2);
      final cc = start(n, CoachingMode.aiGuided);
      await out(3);
      expect(shown(c), CoachingMode.aiGuided, reason: 'premise: C optimistic');

      server.gates[2].complete(false); // C refused
      expect(await cc, isA<PostgrestException>(), reason: 'C still throws');
      await drain();
      expect(shown(c), CoachingMode.coachGuided,
          reason: 'nothing newer than C is out and nothing is confirmed: P');

      server.gates[1].complete(true); // B lands
      expect(await b, isNull);
      await drain();
      expect(shown(c), CoachingMode.selfGuided,
          reason: 'B saved and nothing newer is out (C was answered): the '
              'row must show B');

      server.gates[0].complete(false); // A refused
      expect(await a, isA<PostgrestException>(), reason: 'A still throws');
      await drain();
      expect(shown(c), CoachingMode.selfGuided,
          reason: 'every save answered: the database was last confirmed to '
              'hold B');
    });
  });

  group('B6BF1-R9 · the confirmed mode vs a late load', () {
    // Pins this fix's own `_load` guard (`if (_confirmedBy == 0)`): a read
    // that answers AFTER a write was confirmed must not become the rollback
    // target. Not reachable from Settings today (the row opens the sheet only
    // once the mode is known); notifier level only. It decides nothing about
    // what the late read itself shows (pre-existing; not asserted here).
    test('a save confirmed before the load answers stays the rollback target '
        'when a later save fails', () async {
      server.gateLoad = true;
      final c = ProviderContainer();
      addTearDown(c.dispose);
      c.listen(coachingModeNotifierProvider, (_, __) {});
      await until(() => server.loadGate != null, 'load out');
      expect(c.read(coachingModeNotifierProvider).isLoading, isTrue,
          reason: 'premise: the load has not answered');
      final n = c.read(coachingModeNotifierProvider.notifier);

      final x = start(n, CoachingMode.aiGuided);
      await out(1);
      server.gates[0].complete(true); // X confirmed before the load answers
      expect(await x, isNull);

      server.loadGate!.complete(); // the load answers with the old mode, P
      await until(
          () => server.answered.any((r) =>
              r.isRead &&
              r.target == 'user_profiles' &&
              r.query['select'] == 'coaching_mode'),
          'load answered');
      await drain();

      final y = start(n, CoachingMode.selfGuided);
      await out(2);
      server.gates[1].complete(false); // Y refused
      expect(await y, isA<PostgrestException>(), reason: 'Y still throws');
      await drain();
      expect(shown(c), CoachingMode.aiGuided,
          reason: 'the rollback goes to the CONFIRMED written mode X, not to '
              'the late-loaded P');
    });
  });

  group('B6BF1-R9 · the Settings row', () {
    Future<void> settle(WidgetTester t, [int n = 8]) async {
      for (var i = 0; i < n; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    testWidgets('OVERLAP on screen: the row keeps the newer save\'s mode '
        'when an older save fails, and after the newer one lands',
        (t) async {
      await t.binding.setSurfaceSize(const Size(500, 3000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(ProviderScope(
        overrides: [
          clientPlanProvider.overrideWith((ref) async => ClientPlan.coachGuided),
        ],
        child: MaterialApp(
          home: Consumer(builder: (_, ref, __) {
            ref.watch(myCoachesProvider);
            return const SettingsScreen();
          }),
        ),
      ));
      await settle(t);
      expect(find.text('Coaching Mode'), findsOneWidget, reason: 'premise');
      expect(find.text('AI Guided'), findsNothing, reason: 'premise: P shown');
      final notifier = ProviderScope.containerOf(
              t.element(find.byType(SettingsScreen)))
          .read(coachingModeNotifierProvider.notifier);

      Object? hError;
      var hDone = false, xDone = false;
      unawaited(notifier.setMode(CoachingMode.selfGuided).then<void>((_) {},
          onError: (Object e) {
        hError = e;
      }).whenComplete(() => hDone = true));
      await settle(t, 3);
      expect(server.gates, hasLength(1), reason: 'premise: H is out');
      unawaited(notifier
          .setMode(CoachingMode.aiGuided)
          .whenComplete(() => xDone = true));
      await settle(t, 3);
      expect(server.gates, hasLength(2), reason: 'premise: X is out');
      expect(find.text('AI Guided'), findsOneWidget, reason: 'X optimistic');

      server.gates[0].complete(false);
      await settle(t);
      expect(hDone, isTrue);
      expect(hError, isA<PostgrestException>(), reason: 'H still throws');
      expect(find.text('AI Guided'), findsOneWidget,
          reason: 'H\'s failure must not put P back over X');

      server.gates[1].complete(true);
      await settle(t);
      expect(xDone, isTrue);
      expect(find.text('AI Guided'), findsOneWidget,
          reason: 'X saved: the row shows it');

      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 5));
    });
  });
}
