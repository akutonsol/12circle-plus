import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/create_exercise_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/failing_reads_postgrest.dart';
import '../support/pump_until.dart';
import '../support/row_checking_postgrest.dart';

// Mission 24 · Item 3 · batch FIKD · REVIEW_I3_DE EX-F2 / DE-2: what the
// exercise editor really records when the review submission AND the muscle
// and equipment sync both fail.
//
// create_exercise_media_failures_test.dart pins this case ("both failing make
// ONE message") with a fake service that does not record its own failures
// and fails both steps with the SAME error object. The real service differs
// on both counts: since M23 H-10 `reviewExercise` records its own failure
// (CustomExerciseService.reviewExercise), and every request fails with an
// error of its own. So the old test's record set
// ({CreateExerciseScreen.submitForReview, CreateExerciseScreen.syncRelations})
// is not what a coach's failure leaves. This test pins what it does leave,
// with the REAL CustomExerciseService over the fake PostgREST: the review
// RPC and the sync RPC each refused (500), each its own error. The old tests
// are left as they are (the brief forbids changing their expected values).
//
// Test-only: it passes on the current code; mutation-verified (notes.md).
// REAL: CustomExerciseService.reviewExercise, .updateExercise and
// .syncRelations over the shared fake PostgREST. Only the reads the editor's
// prefill needs (getRawById, getMyExercises) are stubbed, as in
// m23_p3_h10_create_exercise_review_recorded_once_test.dart.

const _uid = '00000000-0000-4000-8000-0000000a24f2';

const _oneMessage = 'Exercise saved, but the muscle and equipment details '
    "couldn't be saved and it wasn't sent for review. Tap Save to try again "
    'in a moment. If it keeps happening, contact support.';

class _Svc extends CustomExerciseService {
  @override
  Future<List<ExerciseDetail>> getMyExercises() async => const [];

  @override
  Future<Map<String, dynamic>?> getRawById(String id) async => {
        'id': id,
        'name': 'Goblet Squat',
        'coach_id': null,
        'content_status': 'draft',
        'visibility': 'global',
        'instructions': ['Brace and sit down between the heels'],
      };
}

void main() {
  late FailingReadsPostgrest server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = FailingReadsPostgrest(_uid);
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> editAsAdminAndSave(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        customExerciseSvcProvider.overrideWithValue(_Svc()),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'admin'}),
        editingExerciseProvider.overrideWith((ref) => 'ex-1'),
      ],
      child: const MaterialApp(home: CreateExerciseScreen()),
    ));
    await pumpUntil(t, () => find.text('Edit Exercise').evaluate().isNotEmpty,
        what: 'the editor');
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    await t.tap(find.text('Save'));
    // Every record of the save is made before its result SnackBar.
    await pumpUntil(t, () => find.byType(SnackBar).evaluate().isNotEmpty,
        what: "the save's result SnackBar");
    await t.pump();
  }

  Future<void> drain(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  bool isReview(String w) => w.contains('/rpc/review_exercise_content');
  bool isSync(String w) => w.contains('/rpc/sync_exercise_relations');

  testWidgets(
      'review AND sync refused, each its own error: each recorded once — the '
      'review by the service, the sync by the editor — in ONE message',
      (t) async {
    server
      ..mode = WriteMode.serverError
      ..modeAppliesTo = (w) => isReview(w) || isSync(w);
    await editAsAdminAndSave(t);
    expect(server.writes.where(isReview), hasLength(1), reason: 'premise');
    expect(server.writes.where(isSync), hasLength(1), reason: 'premise');
    expect(reported.map((f) => f.origin), hasLength(2));
    expect(reported.map((f) => f.origin).toSet(), {
      'CustomExerciseService.reviewExercise',
      'CreateExerciseScreen.syncRelations',
    });
    expect(identical(reported.first.error, reported.last.error), isFalse,
        reason: 'premise: two failures, two errors');
    expect(find.text(_oneMessage), findsOneWidget);
    expect(find.byType(SnackBar), findsOneWidget, reason: 'ONE message');
    await drain(t);
  });

  testWidgets('control: the sync refused alone is recorded by the editor',
      (t) async {
    server
      ..mode = WriteMode.serverError
      ..modeAppliesTo = isSync;
    await editAsAdminAndSave(t);
    expect(
        reported.map((f) => f.origin), ['CreateExerciseScreen.syncRelations']);
    expect(
        find.text('Exercise saved, but the muscle and equipment details '
            "couldn't be saved. Tap Save to try again in a moment. If it "
            'keeps happening, contact support.'),
        findsOneWidget);
    await drain(t);
  });
}
