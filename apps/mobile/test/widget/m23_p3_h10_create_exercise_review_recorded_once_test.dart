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

// Mission 23 · P3 · H-10 follow-on (review F-1/F-2) · a failed review
// submission from the exercise editor is recorded once.
//
// Since H-10, CustomExerciseService.reviewExercise records its own failure
// (`_failed`). The editor records the same error as
// `CreateExerciseScreen.submitForReview` unless the service already did; it
// checked that with `identical(error, svc.recordedError)` ~100 lines later,
// after the `video_variants` update. When that update ALSO fails, its own
// `_failed` replaces `recordedError`, the check misses, and the review
// failure is recorded a second time. The check is now taken right after
// reviewExercise returns.
//
// REAL: CustomExerciseService.reviewExercise and .updateExercise over the
// shared fake PostgREST (the review RPC and the video_variants PATCH refused,
// 500). Only the reads the editor's prefill needs (getRawById,
// getMyExercises) and syncRelations are stubbed.
// HOW TO SEE IT FAIL: test `!identical(reviewSubmitError, svc.recordedError)`
// at the report site instead of the flag captured after reviewExercise — a
// third entry, CreateExerciseScreen.submitForReview.

const _uid = '00000000-0000-4000-8000-0000000a2320';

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

  @override
  Future<bool> syncRelations(String exerciseId, Map<String, dynamic> j) async =>
      true;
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

  Future<void> editAsAdminAndSave(WidgetTester t, _Svc svc) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        customExerciseSvcProvider.overrideWithValue(svc),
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
  }

  Future<void> drain(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  /// M24 · M23-EX-PUMP: waits for the save's result SnackBar, not a fixed
  /// pump budget. Every record of the save is made before that SnackBar is
  /// shown (create_exercise_screen.dart, the report site precedes it), so the
  /// sink is complete when it appears.
  Future<void> saidTheResult(WidgetTester t) async {
    await pumpUntil(t, () => find.byType(SnackBar).evaluate().isNotEmpty,
        what: "the save's result SnackBar");
    await t.pump();
  }

  bool isReview(String w) => w.contains('/rpc/review_exercise_content');
  bool isVideoPatch(String w) =>
      w.startsWith('PATCH') && w.contains('video_variants');

  testWidgets(
      'review refused AND the video update refused: each failure is recorded '
      'once, by the service', (t) async {
    server
      ..mode = WriteMode.serverError
      ..modeAppliesTo = (w) => isReview(w) || isVideoPatch(w);
    await editAsAdminAndSave(t, _Svc());
    await pumpUntil(t, () => server.writes.any(isVideoPatch),
        what: 'the video_variants update');
    await saidTheResult(t);
    expect(server.writes.where(isReview), hasLength(1),
        reason: 'premise: the review was submitted');
    expect(
        reported.map((f) => f.origin),
        [
          'CustomExerciseService.reviewExercise',
          'CustomExerciseService.updateExercise',
        ],
        reason: 'THE defect: the review failure was recorded a second time '
            'as CreateExerciseScreen.submitForReview');
    await drain(t);
  });

  testWidgets('control: review refused alone is recorded once, by the service',
      (t) async {
    server
      ..mode = WriteMode.serverError
      ..modeAppliesTo = isReview;
    await editAsAdminAndSave(t, _Svc());
    await pumpUntil(t, () => server.writes.any(isVideoPatch),
        what: 'the video_variants update');
    await saidTheResult(t);
    expect(reported.map((f) => f.origin),
        ['CustomExerciseService.reviewExercise']);
    await drain(t);
  });
}
