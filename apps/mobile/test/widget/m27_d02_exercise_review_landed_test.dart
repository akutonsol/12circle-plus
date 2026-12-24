import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/presentation/exercise_review_screen.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · D-02, sweep row #51: the admin exercise review queue.
//
// An admin approves a submission; while the update is out the screen that
// made it goes (A -> B -> A, or closed), and a new copy of the queue is
// opened. When the update lands the new copy read the queue BEFORE it, and
// kept the approved submission on screen until reopened: the re-read sat
// behind `if (!mounted) return`. Now the screen that made the write says it
// landed (sayLanded) and every other open copy re-reads (onLanded).
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope).
// HOW TO SEE IT FAIL: lib file from
// cplus-run/mission27/implementations/B1_core/before/.

bool _queue(Sent s) =>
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

  Future<HeldWrite> startApprove(WidgetTester t) async {
    await mountLanded(t, pages);
    await openPage(t, 'review');
    expect(find.text('Landmine Press'), findsOneWidget, reason: 'premise');
    final w = holdA(server, 'PATCH', 'custom_exercises', where: _approve);
    await t.tap(find.text('Approve'));
    await pumpUntil(t, () => w.out, what: 'the approve is out');
    return w;
  }

  testWidgets(
      'THE defect: A -> B -> A while an approve is out, a new queue opened: '
      'it lands and the new queue is read again', (t) async {
    final w = await startApprove(t);
    await switchAwayAndBack(t);
    await openPage(t, 'review');
    expect(find.text('Landmine Press'), findsOneWidget,
        reason:
            'premise: the new copy read the queue before the approve landed');
    final before = server.readsBy(memberA, _queue);
    final ofB = server.readsBy(memberB, _queue);
    server.tables['custom_exercises'] =
        []; // what the queue holds once it lands
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _queue), before + 1);
    expect(find.text('Landmine Press'), findsNothing,
        reason: 'the new copy shows the queue as it is after the approve');
    expect(server.readsBy(memberB, _queue), ofB, reason: 'nothing for B');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets('closed and reopened while an approve is out: read again once',
      (t) async {
    final w = await startApprove(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'review');
    final before = server.readsBy(memberA, _queue);
    server.tables['custom_exercises'] = [];
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _queue), before + 1);
    expect(find.text('Landmine Press'), findsNothing);
    await unmountLanded(t);
  });

  testWidgets(
      "control: A -> B while it is out, B opens the queue: B's copy reads "
      'nothing more, and nothing is read as A', (t) async {
    final w = await startApprove(t);
    await switchTo(t, memberB);
    await openPage(t, 'review');
    expect(landedListenerCount, 1, reason: "premise: B's copy listens");
    final ofA = server.readsBy(memberA, _queue);
    final ofB = server.readsBy(memberB, _queue);
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _queue), ofA);
    expect(server.readsBy(memberB, _queue), ofB);
    await unmountLanded(t);
  });

  testWidgets(
      'control: no switch, the screen stays: read again once, by itself',
      (t) async {
    final w = await startApprove(t);
    final before = server.readsBy(memberA, _queue);
    server.tables['custom_exercises'] = [];
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _queue), before + 1,
        reason: 'its own re-read; no second one from the signal');
    expect(find.text('Landmine Press'), findsNothing);
    await unmountLanded(t);
  });

  testWidgets(
      'control: a refused approve after the screen closed reads nothing',
      (t) async {
    server.failing = _approve;
    final w = await startApprove(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'review');
    final before = server.readsBy(memberA, _queue);
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _queue), before,
        reason: 'nothing changed, so nothing to re-read');
    expect(find.text('Landmine Press'), findsOneWidget);
    expect(reported, isNotEmpty, reason: 'the refusal is recorded');
    await unmountLanded(t);
  });

  testWidgets(
      'the screen that made the approve is still mounted under a newer copy: '
      'the newer copy reads again once and shows the queue after it',
      (t) async {
    final w = await startApprove(t);
    await pushAgain(t, 'review');
    expect(landedListenerCount, 2, reason: 'premise: both copies are mounted');
    final before = server.readsBy(memberA, _queue);
    server.tables['custom_exercises'] = [];
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _queue), before + 2,
        reason: 'the sender re-reads itself and the newer copy once');
    expect(find.text('Landmine Press'), findsNothing,
        reason: 'the copy on screen shows the queue after the approve');
    await unmountLanded(t);
  });

  testWidgets('one listener per open queue, none after it closes', (t) async {
    await mountLanded(t, pages);
    expect(landedListenerCount, 0);
    await openPage(t, 'review');
    expect(landedListenerCount, 1);
    await closePage(t);
    expect(landedListenerCount, 0);
    await unmountLanded(t);
  });
}
