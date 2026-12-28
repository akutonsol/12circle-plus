import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/settings/presentation/settings_screen.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 32 · LA-1 · item 5 (sweep_qa finding 5, class M27R B4-F4): the
// weight unit after a lost answer.
//
// The `unit_preference` update commits, then the answer is lost
// (`http.ClientException`). `_persistUnit` answered false, the toggle reverted
// to the old unit, and `currentUserProfileProvider` (never disposed) was not
// read again: the app-wide load formatter (`memberPrefersMetricProvider`)
// kept the old unit until a restart, when the app suddenly showed the other
// one. Now a lost answer is followed by the same profile re-read as a save,
// and the toggle shows the unit that read returns. The revert and the
// connection wording at the moment of failure are unchanged; a refusal the
// server answered reads nothing.
//
// MOCKED: support/row_checking_postgrest.dart for the update (it commits to
// [_stored] before its answer is lost); the profile read is an override that
// answers [_stored], counted.
// HOW TO SEE IT FAIL: settings_screen.dart at 39be922 (log
// eng_la1_5_before.*).

const _uid = '00000000-0000-4000-8000-00000032a105';
const _offline =
    "Couldn't save your unit preference — check your connection and try again.";
const _failed = "Couldn't save your unit preference — try again in a moment. "
    'If it keeps happening, contact support.';

enum _Update { ok, lostAfterCommit, lostBeforeCommit, refused }

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// The stored `unit_preference`.
  String stored = 'metric';
  _Update update = _Update.ok;
  int unitWrites = 0;

  @override
  void reset() {
    super.reset();
    stored = 'metric';
    update = _Update.ok;
    unitWrites = 0;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method == 'PATCH' &&
        request.url.path.endsWith('/user_profiles') &&
        request is http.Request &&
        request.body.contains('unit_preference')) {
      unitWrites++;
      final to = request.body.contains('"metric"') ? 'metric' : 'imperial';
      switch (update) {
        case _Update.refused:
          mode = WriteMode.serverError;
          return super.send(request);
        case _Update.lostBeforeCommit:
          throw http.ClientException('Connection refused', request.url);
        case _Update.lostAfterCommit:
          stored = to;
          throw http.ClientException(
              'Connection closed before full header was received',
              request.url);
        case _Update.ok:
          // Stored once the server answers (so a held save holds the row).
          final answer = await super.send(request);
          stored = to;
          return answer;
      }
    }
    return super.send(request);
  }
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];
  late ProviderContainer c;
  var profileReads = 0;

  /// When set, a profile read waits on it (answering what is stored then).
  Completer<void>? profileGate;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    profileReads = 0;
    profileGate = null;
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> openSettings(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    c = ProviderContainer(overrides: [
      currentUserProvider
          .overrideWithValue(Supabase.instance.client.auth.currentUser),
      currentUserProfileProvider.overrideWith((ref) async {
        if (ref.watch(currentUserProvider) == null) return null;
        profileReads++;
        final gate = profileGate;
        if (gate != null) await gate.future;
        return {
          'id': _uid,
          'role': 'client',
          'first_name': 'Ana',
          'last_name': 'Lee',
          'unit_preference': server.stored,
        };
      }),
      clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
    ]);
    addTearDown(c.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: SettingsScreen()),
    ));
    await t.pumpAndSettle();
    expect(selected(t), 'KG', reason: 'premise: a metric member');
    expect(c.read(memberPrefersMetricProvider), isTrue, reason: 'premise');
  }

  Future<void> tapLb(WidgetTester t) async {
    await t.tap(find.text('LB').first);
    await t.pumpAndSettle();
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  testWidgets(
      'THE defect: LB was stored but the answer was lost; the profile is read '
      'again, and the app and the toggle show LB', (t) async {
    await openSettings(t);
    final before = profileReads;
    server.update = _Update.lostAfterCommit;
    await tapLb(t);
    expect(server.unitWrites, 1, reason: 'premise: one update sent');
    expect(server.stored, 'imperial', reason: 'premise: the server holds lb');
    expect(reported.map((f) => f.origin), ['settings.persistUnit']);
    expect(reported.single.error, isA<http.ClientException>());
    expect(find.text(_offline), findsOneWidget,
        reason: 'unchanged: the connection wording');
    expect(profileReads, before + 1,
        reason: 'THE defect (B4-F4 class): no re-read after a lost answer');
    expect(c.read(memberPrefersMetricProvider), isFalse,
        reason: 'THE defect: the app kept showing loads in kg');
    expect(selected(t), 'LB',
        reason: 'the toggle shows the unit the server holds');
    expect(t.takeException(), isNull);
    await close(t);
  });

  // M33 · PK-7 (survey D14; team/la1_qa_r1.out note 2): the ORDER of what is
  // shown after a lost answer on a save that committed. While the re-read is
  // out the toggle shows KG (reverted, the unsaved LB is never shown as
  // stored) with the connection wording, and the app's unit is still kg;
  // only when the read lands does LB appear, in both.
  testWidgets(
      'PK-7: LB stored, answer lost: first KG and the connection wording while '
      'the re-read is out, then LB once it lands', (t) async {
    await openSettings(t);
    final before = profileReads;
    server.update = _Update.lostAfterCommit;
    profileGate = Completer<void>();
    await t.tap(find.text('LB').first);
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(server.unitWrites, 1, reason: 'premise: one update sent');
    expect(server.stored, 'imperial', reason: 'premise: the server holds lb');
    expect(profileReads, before + 1, reason: 'premise: the re-read is out');
    expect(selected(t), 'KG',
        reason: 'first: reverted while the read is out (the optimistic LB is '
            'not kept as if stored)');
    expect(find.text(_offline), findsOneWidget,
        reason: 'first: the connection wording, as today');
    expect(c.read(memberPrefersMetricProvider), isTrue,
        reason: 'first: the app is still in kg until the read lands');
    profileGate!.complete();
    profileGate = null;
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(selected(t), 'LB', reason: 'then: the unit the server holds');
    expect(c.read(memberPrefersMetricProvider), isFalse,
        reason: 'then: the app shows lb too');
    expect(profileReads, before + 1, reason: 'one re-read');
    expect(t.takeException(), isNull);
    await close(t);
  });

  testWidgets(
      'control: a lost answer that did NOT store it: read again; KG stays',
      (t) async {
    await openSettings(t);
    final before = profileReads;
    server.update = _Update.lostBeforeCommit;
    await tapLb(t);
    expect(server.stored, 'metric', reason: 'premise: nothing stored');
    expect(find.text(_offline), findsOneWidget);
    expect(profileReads, before + 1);
    expect(selected(t), 'KG', reason: 'reverted, as today');
    expect(c.read(memberPrefersMetricProvider), isTrue);
    await close(t);
  });

  testWidgets(
      'control: a refusal the server answered (500) reverts, says so and '
      'reads nothing, as today', (t) async {
    await openSettings(t);
    final before = profileReads;
    server.update = _Update.refused;
    await tapLb(t);
    expect(server.unitWrites, 1, reason: 'premise');
    expect(reported.single.error, isA<PostgrestException>());
    expect(find.text(_failed), findsOneWidget);
    expect(selected(t), 'KG');
    expect(profileReads, before, reason: 'no re-read after a refusal');
    await close(t);
  });

  testWidgets(
      'control: a new save started while the lost answer\'s re-read is out '
      'is not overwritten by that read', (t) async {
    await openSettings(t);
    final before = profileReads;
    server.update = _Update.lostBeforeCommit;
    profileGate = Completer<void>();
    await t.tap(find.text('LB').first);
    await t.pump(const Duration(milliseconds: 50));
    await t.pump(const Duration(milliseconds: 50));
    expect(selected(t), 'KG', reason: 'premise: reverted');
    expect(profileReads, before + 1,
        reason: 'premise: the re-read is out (held)');
    // A second save, held at the server, starts while that read is out.
    server.update = _Update.ok;
    server.gate = Completer<void>();
    final held = profileGate!;
    profileGate = null;
    t.state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
        .clearSnackBars();
    await t.tap(find.text('LB').first);
    await t.pump(const Duration(milliseconds: 50));
    expect(selected(t), 'LB', reason: 'premise: the second save is optimistic');
    // The earlier re-read answers (the server still holds metric).
    held.complete();
    await t.pump(const Duration(milliseconds: 50));
    await t.pump(const Duration(milliseconds: 50));
    expect(selected(t), 'LB',
        reason: 'the re-read of the earlier failure must not draw KG over a '
            'save that is still out (never an unsaved state as stored, nor '
            'a stale read over a newer save)');
    server.gate!.complete();
    await t.pumpAndSettle();
    expect(selected(t), 'LB');
    expect(server.stored, 'imperial');
    expect(c.read(memberPrefersMetricProvider), isFalse);
    await close(t);
  });

  testWidgets('control: a stored LB keeps LB and re-reads, as before',
      (t) async {
    await openSettings(t);
    final before = profileReads;
    await tapLb(t);
    expect(selected(t), 'LB');
    expect(find.byType(SnackBar), findsNothing);
    expect(profileReads, before + 1);
    expect(c.read(memberPrefersMetricProvider), isFalse);
    await close(t);
  });
}

/// The highlighted unit: the one whose pill has a non-transparent fill.
String selected(WidgetTester t) {
  for (final u in ['KG', 'LB']) {
    final box = t.widget<AnimatedContainer>(find
        .ancestor(of: find.text(u).first, matching: find.byType(AnimatedContainer))
        .first);
    final color = (box.decoration as BoxDecoration?)?.color;
    if (color != null && color != Colors.transparent) return u;
  }
  return 'none';
}
