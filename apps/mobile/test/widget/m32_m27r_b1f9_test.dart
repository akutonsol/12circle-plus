import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/presentation/exercise_review_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · M27R · B1-F9 (REVIEW_B1.md:167-173, FINDINGS_DISPOSITION row
// :35): the admin exercise review queue's `_moderate` had no owner check
// after the approve/reject await.
//
// Admin A approves; while the update is out B signs in. Until the next frame
// A's review screen is still mounted (the gap between the auth event and the
// frame, or a hidden tab). When the update lands, `_moderate` passed its
// `mounted` check and re-read the queue: the read went out with B's token,
// into A's tree, which is never drawn again (and A's "approved" SnackBar was
// shown into that tree). Now, as the sibling screens do, it asks
// `stoppedFor(owner, …)` after the await: nothing more is read or said for
// an account that is no longer signed in, and that is recorded.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope).
// No frame is drawn between the switch and the answer (switchNoFrame /
// settleNoFrame), so the old tree is still mounted when the write lands.
// HOW TO SEE IT FAIL: exercise_review_screen.dart at c953e46 / 5037ec7
// (logs eng_m27r_b1f9_before.*).

bool _queue(Sent s) =>
    s.method == 'GET' &&
    s.table == 'custom_exercises' &&
    s.query.contains('submission_status=eq.pending');

bool _approve(Sent s) => s.query.contains('id=eq.ex-1');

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
    server.tables['custom_exercises'] = [
      {
        'id': 'ex-1',
        'name': 'Landmine Press',
        'submission_status': 'pending',
        'visibility': 'private',
      }
    ];
  });
  tearDown(resetFailureSink);

  final pages = {'review': () => const ExerciseReviewScreen()};

  Future<HeldWrite> startModerate(WidgetTester t, String action) async {
    await mountLanded(t, pages);
    await openPage(t, 'review');
    expect(find.text('Landmine Press'), findsOneWidget, reason: 'premise');
    final w = holdA(server, 'PATCH', 'custom_exercises', where: _approve);
    await t.tap(find.text(action));
    await pumpUntil(t, () => w.out, what: 'the $action is out');
    return w;
  }

  /// Lets [w] answer with real time and NO frame; waits until it is answered.
  Future<void> releaseNoFrame(WidgetTester t, HeldWrite w) async {
    w.gate.complete();
    for (var i = 0; i < 400 && !w.answered; i++) {
      await settleNoFrame(t, rounds: 1);
    }
    expect(w.answered, isTrue, reason: 'premise: the write was answered');
    await settleNoFrame(t, rounds: 12);
  }

  bool stoppedRecorded() => reported.any((f) =>
      f.origin == 'ExerciseReviewScreen._moderate' &&
      '${f.error}'.contains('the signed-in account changed'));

  for (final action in ['Approve', 'Reject']) {
    testWidgets(
        'THE defect ($action): B signs in while it is out, the old tree is '
        'still mounted when it lands: nothing is read as B, and the stop is '
        'recorded', (t) async {
      final w = await startModerate(t, action);
      final ofB = server.readsBy(memberB, _queue);
      final ofA = server.readsBy(memberA, _queue);
      await switchNoFrame(t, memberB);
      expect(find.text('Global Library Review'), findsOneWidget,
          reason: "premise: A's review screen is still mounted (no frame)");
      expect(Supabase.instance.client.auth.currentUser?.id, memberB,
          reason: 'premise: B is signed in');
      await releaseNoFrame(t, w);
      expect(server.readsBy(memberB, _queue), ofB,
          reason: "THE defect (B1-F9): A's screen re-read the queue with B's "
              'token after the write landed');
      expect(server.readsBy(memberA, _queue), ofA,
          reason: 'and nothing as A either: A is not signed in');
      expect(stoppedRecorded(), isTrue,
          reason: 'the stop is recorded, as stoppedFor does elsewhere');
      await settleReal(t);
      expect(t.takeException(), isNull);
      await unmountLanded(t);
    });
  }

  testWidgets(
      'control: no switch, no frame either: the screen re-reads the queue as '
      'A once when it lands (so the zero above is the owner check, not the '
      'missing frame)', (t) async {
    final w = await startModerate(t, 'Approve');
    final ofA = server.readsBy(memberA, _queue);
    final ofB = server.readsBy(memberB, _queue);
    server.tables['custom_exercises'] = [];
    await releaseNoFrame(t, w);
    expect(server.readsBy(memberA, _queue), ofA + 1,
        reason: 'its own re-read, sent without a frame');
    expect(server.readsBy(memberB, _queue), ofB);
    expect(stoppedRecorded(), isFalse);
    await settleReal(t);
    expect(find.text('"Landmine Press" approved to the global library.'),
        findsOneWidget,
        reason: 'the admin who is still signed in is told, as before');
    await unmountLanded(t);
  });
}
