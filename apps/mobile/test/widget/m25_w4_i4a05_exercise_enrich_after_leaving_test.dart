import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:circle_fitness/features/exercise_database/domain/exercise_database_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/exercise_detail_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 25 · W4 · I4A-05 (REVIEW_I4_ASYNC): Exercise detail, admin "Enrich
// with AI". After the enrichment (an Edge Function, several seconds) and the
// re-read of the exercise, the screen refreshed the library lists through its
// own `ref`, with no mounted check and no try:
// - Back during the re-read: `ref.invalidate` threw an UNCAUGHT StateError
//   ("Cannot use "ref" after the widget was disposed").
// - Back during the enrichment: `if (!mounted) return` came first, so the
//   lists were never refreshed, and the new coaching content stayed out of
//   the library until something else re-read it.
//
// Now the container and the signed-in account are taken before the first
// wait (M19 SA-7 (b), as M24 I4A-01 did for blocking), and once the
// enrichment succeeded the lists are refreshed through that container, for
// the account that asked, whether or not the page is still open. Nothing new
// is said or drawn.
//
// MOCKED: a signed-in Supabase (support/row_checking_postgrest.dart) and a
// CustomExerciseService whose enrichment and re-read are held.
// HOW TO SEE IT FAIL: exercise_detail_screen.dart from
// cplus-run/mission25/impl/W4/before/ (logs/I4A-05_before.log).

const _uid = '00000000-0000-4000-8000-0000000a405a';

class _HeldService extends CustomExerciseService {
  Completer<({bool ok, Object? error})>? enrichGate;
  Completer<ExerciseDetail?>? rereadGate;
  int globalReads = 0;
  int myReads = 0;

  @override
  Future<({bool ok, Object? error})> enrichWithAI(String slug) =>
      (enrichGate = Completer()).future;

  @override
  Future<ExerciseDetail?> getExerciseBySlug(String slug) =>
      (rereadGate = Completer()).future;

  @override
  Future<List<ExerciseDetail>> getGlobalApprovedExercises() async {
    globalReads++;
    return const [];
  }

  @override
  Future<List<ExerciseDetail>> getMyExercises() async {
    myReads++;
    return const [];
  }
}

void main() {
  final server = RowCheckingPostgrest(_uid);
  final reported = <AppFailure>[];
  late _HeldService svc;
  late ProviderContainer container;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() async {
    if (Supabase.instance.client.auth.currentUser?.id != _uid) {
      await restoreSeededSession(server);
    }
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    svc = _HeldService();
    // The app's container: it outlives the page, as the app root's does.
    container = ProviderContainer(overrides: [
      customExerciseSvcProvider.overrideWithValue(svc),
      currentUserProvider
          .overrideWithValue(Supabase.instance.client.auth.currentUser),
      currentUserProfileProvider
          .overrideWith((ref) async => {'id': _uid, 'role': 'admin'}),
      selectedExerciseDetailProvider.overrideWith((ref) =>
          ExerciseDetail.fromJson(
              {'id': 'ex-1', 'name': 'Goblet Squat', 'slug': 'goblet-squat'})),
    ]);
    // The library lists are shown elsewhere in the app (listened to).
    container.listen(globalApprovedExercisesProvider, (_, __) {});
    container.listen(myExercisesProvider, (_, __) {});
  });
  tearDown(() {
    container.dispose();
    resetFailureSink();
  });

  Future<void> tapEnrich(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2400);
    addTearDown(t.view.reset);
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, __) => const ExerciseDetailScreen()),
      GoRoute(
          path: '/exercise-detail',
          builder: (_, __) => const Scaffold(body: Text('REOPENED DETAIL'))),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
        container: container, child: MaterialApp.router(routerConfig: router)));
    await t.pumpAndSettle();
    expect(svc.globalReads, 1, reason: 'premise: the lists were read once');
    expect(svc.myReads, 1, reason: 'premise');
    await t.tap(find.text('Enrich with AI'));
    await t.pump();
    expect(svc.enrichGate, isNotNull, reason: 'premise: enrichment asked');
  }

  /// Back: the page is gone; the app (and its container) stays.
  Future<void> leave(WidgetTester t) async {
    await t.pumpWidget(UncontrolledProviderScope(
        container: container, child: const SizedBox()));
    await t.pump();
  }

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets(
      'Back during the re-read: nothing is thrown, and the lists are '
      're-read', (t) async {
    await tapEnrich(t);
    svc.enrichGate!.complete((ok: true, error: null));
    await t.pump();
    expect(svc.rereadGate, isNotNull, reason: 'premise: the re-read went out');
    await leave(t);
    svc.rereadGate!.complete(
        ExerciseDetail.fromJson({'id': 'ex-1', 'name': 'Goblet Squat'}));
    await settle(t);
    expect(t.takeException(), isNull,
        reason: 'THE defect: ref.invalidate after the page was disposed threw '
            'an uncaught StateError');
    expect(svc.globalReads, 2, reason: 'the library is re-read');
    expect(svc.myReads, 2);
    expect(reported, isEmpty);
  });

  testWidgets(
      'Back during the enrichment: the enrichment succeeded, so the lists are '
      're-read', (t) async {
    await tapEnrich(t);
    await leave(t);
    svc.enrichGate!.complete((ok: true, error: null));
    await settle(t);
    expect(t.takeException(), isNull);
    expect(svc.globalReads, 2,
        reason: 'THE defect: the page had closed, so the library lists were '
            'never refreshed and the new content stayed out of them');
    expect(svc.myReads, 2);
    expect(reported, isEmpty);
  });

  testWidgets(
      'control: the enrichment failed — the lists are not re-read, nothing '
      'is thrown', (t) async {
    await tapEnrich(t);
    await leave(t);
    svc.enrichGate!.complete((ok: false, error: StateError('refused')));
    await settle(t);
    expect(t.takeException(), isNull);
    expect(svc.globalReads, 1);
    expect(svc.myReads, 1);
  });

  testWidgets(
      'control: the admin signed out during the enrichment — nothing is '
      're-read for them, nothing is thrown', (t) async {
    await tapEnrich(t);
    await leave(t);
    await Supabase.instance.client.auth.signOut(scope: SignOutScope.local);
    svc.enrichGate!.complete((ok: true, error: null));
    await settle(t);
    expect(t.takeException(), isNull);
    expect(svc.globalReads, 1,
        reason: 'the account that asked is gone: its container would be '
            'disposed (AccountScope), and nothing of theirs is refreshed');
    expect(svc.myReads, 1);
  });

  testWidgets(
      'positive control: staying on the page — the lists are re-read once, '
      'and the refreshed page opens', (t) async {
    await tapEnrich(t);
    svc.enrichGate!.complete((ok: true, error: null));
    await t.pump();
    svc.rereadGate!.complete(
        ExerciseDetail.fromJson({'id': 'ex-1', 'name': 'Goblet Squat'}));
    await t.pumpAndSettle();
    expect(find.text('REOPENED DETAIL'), findsOneWidget);
    expect(svc.globalReads, 2);
    expect(svc.myReads, 2);
    expect(reported, isEmpty);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  });
}
