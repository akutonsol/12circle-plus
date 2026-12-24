import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/presentation/content_review_queue_screen.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · D-02, sweep row #220: the content review queue (`_act`).
//
// An editor approves the exercise on screen; while the review is out the
// screen that made it goes (A -> B -> A, or closed) and a new copy of the
// queue is opened. It read the queue BEFORE the review landed and kept the
// reviewed exercise in it until reopened: the screen that made the review
// only moves on to its own next exercise. Now that screen says the review
// landed (sayLanded) and every other open copy reads the queue again
// (onLanded), once its role gate has let the member in; the newest read wins.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// both are admins.
// HOW TO SEE IT FAIL: lib file from
// cplus-run/mission27/implementations/B3_d02_sites/before/.

bool _queue(Sent s) =>
    s.table == 'exercises' && s.query.contains('content_status=in.');

bool _review(Sent s) => s.table == 'review_exercise_content';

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
      for (final u in [memberA, memberB]) {'id': u, 'role': 'admin'},
    ];
    server.tables['exercises'] = [
      {
        'id': 'ex-1',
        'name': 'Hip Hinge',
        'muscle_group': 'Hamstrings',
        'content_status': 'ai_generated',
        'ai_confidence': 72,
      }
    ];
  });
  tearDown(resetFailureSink);

  final pages = {'queue': () => const ContentReviewQueueScreen()};

  Future<void> shows(WidgetTester t, String text) =>
      pumpUntil(t, () => find.text(text).evaluate().isNotEmpty,
          what: '"$text" on screen');

  Future<HeldWrite> startApprove(WidgetTester t) async {
    await mountLanded(t, pages);
    await openPage(t, 'queue');
    await shows(t, 'Hip Hinge');
    final w = holdA(server, 'POST', 'review_exercise_content');
    await t.tap(find.text('Approve'));
    await pumpUntil(t, () => w.out, what: 'the review is out');
    return w;
  }

  void reviewed() => server.tables['exercises'] = [];

  /// Holds the first request [match] accepts from now on, and only that one.
  HeldWrite holdFirst(bool Function(Sent) match) {
    final mark = server.log.length;
    Sent? first;
    return HeldWrite(server, (s) {
      if (first == null && match(s) && server.log.indexOf(s) >= mark) first = s;
      return identical(s, first);
    });
  }

  testWidgets(
      'THE defect: A -> B -> A while a review is out, a new queue opened: '
      'it lands and the new queue is read again, once', (t) async {
    final w = await startApprove(t);
    await switchAwayAndBack(t);
    await openPage(t, 'queue');
    await shows(t, 'Hip Hinge');
    final before = server.readsBy(memberA, _queue);
    final ofB = server.readsBy(memberB, _queue);
    reviewed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _queue), before + 1);
    expect(find.text('Hip Hinge'), findsNothing,
        reason: 'the new copy shows the queue as it is after the review');
    expect(find.text('Nothing awaiting review'), findsOneWidget);
    expect(server.readsBy(memberB, _queue), ofB, reason: 'nothing for B');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets('closed and reopened while a review is out: read again once',
      (t) async {
    final w = await startApprove(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'queue');
    await shows(t, 'Hip Hinge');
    final before = server.readsBy(memberA, _queue);
    reviewed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _queue), before + 1);
    expect(find.text('Nothing awaiting review'), findsOneWidget);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      "control: A -> B while it is out, B opens the queue: B's copy reads "
      'nothing more, and nothing is read as A', (t) async {
    final w = await startApprove(t);
    await switchTo(t, memberB);
    await openPage(t, 'queue');
    await shows(t, 'Hip Hinge');
    expect(landedListenerCount, 1, reason: "premise: B's copy listens");
    final ofA = server.readsBy(memberA, _queue);
    final ofB = server.readsBy(memberB, _queue);
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _queue), ofA);
    expect(server.readsBy(memberB, _queue), ofB);
    await unmountLanded(t);
  });

  testWidgets(
      'control: no switch, the screen stays: it moves on by itself and '
      'reads nothing', (t) async {
    final w = await startApprove(t);
    final before = server.readsBy(memberA, _queue);
    reviewed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _queue), before,
        reason: 'the screen that made the review moves on without a read; '
            'the signal is not for it');
    expect(find.textContaining('Queue cleared'), findsOneWidget);
    await unmountLanded(t);
  });

  testWidgets('control: a refused review after the screen closed reads nothing',
      (t) async {
    server.failing = _review;
    final w = await startApprove(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'queue');
    await shows(t, 'Hip Hinge');
    final before = server.readsBy(memberA, _queue);
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _queue), before,
        reason: 'nothing changed, so nothing to read again');
    expect(find.text('Hip Hinge'), findsOneWidget);
    expect(reported.map((f) => f.origin),
        contains('CustomExerciseService.reviewExercise'),
        reason: 'the refusal is recorded');
    await unmountLanded(t);
  });

  testWidgets(
      "the new copy's own first read is still out when the review lands: "
      'the newer read is the one shown', (t) async {
    final w = await startApprove(t);
    await closePage(t);
    // The new copy's first read is held; its answer is the queue as it was.
    final first = holdFirst((s) => _queue(s) && s.who == memberA);
    await openPage(t, 'queue');
    await pumpUntil(t, () => first.out, what: "the new copy's first read");
    reviewed();
    await releaseLanded(t, w);
    expect(find.text('Nothing awaiting review'), findsOneWidget,
        reason: 'premise: the read caused by the review has answered');
    await releaseLanded(t, first);
    expect(find.text('Hip Hinge'), findsNothing,
        reason: 'an older answer does not overwrite the newer one');
    expect(find.text('Nothing awaiting review'), findsOneWidget);
    await unmountLanded(t);
  });

  testWidgets(
      "the review lands while the new copy's role gate is still shut: "
      'it reads once, after the gate opens', (t) async {
    final w = await startApprove(t);
    await switchAwayAndBack(t);
    final profile =
        holdFirst((s) => s.table == 'user_profiles' && s.who == memberA);
    final before = server.readsBy(memberA, _queue);
    await openPage(t, 'queue');
    await pumpUntil(t, () => profile.out, what: 'the role read');
    reviewed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _queue), before,
        reason: 'nothing is read before the role is confirmed');
    await releaseLanded(t, profile);
    await shows(t, 'Nothing awaiting review');
    expect(server.readsBy(memberA, _queue), before + 1,
        reason: 'the first read, after the gate; no second one');
    await unmountLanded(t);
  });

  testWidgets(
      'the screen that made the review is still mounted under a newer copy: '
      'the newer copy reads again once and shows the queue after it',
      (t) async {
    final w = await startApprove(t);
    await pushAgain(t, 'queue');
    expect(landedListenerCount, 2, reason: 'premise: both copies are mounted');
    await shows(t, 'Hip Hinge');
    final before = server.readsBy(memberA, _queue);
    reviewed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _queue), before + 1,
        reason: 'the newer copy once; the sender moves on without a read');
    expect(find.text('Nothing awaiting review'), findsOneWidget,
        reason: 'the copy on screen shows the queue after the review');
    await unmountLanded(t);
  });

  testWidgets(
      "REVIEW_B2 F2: another copy's review lands while this copy's own "
      'review is out: read once that one has settled, and the place in the '
      'queue is right', (t) async {
    server.tables['exercises']!.add({
      'id': 'ex-2',
      'name': 'Muscle Up',
      'content_status': 'ai_generated',
      'ai_confidence': 80,
    });
    await mountLanded(t, pages);
    await openPage(t, 'queue');
    await shows(t, 'Hip Hinge');
    final x = holdFirst(_review);
    await t.tap(find.text('Approve'));
    await pumpUntil(t, () => x.out, what: "X's review is out");
    await pushAgain(t, 'queue');
    await shows(t, 'Hip Hinge');
    final y = holdFirst(_review);
    await t.tap(find.text('Approve'));
    await pumpUntil(t, () => y.out, what: "Y's review is out");
    final before = server.readsBy(memberA, _queue);
    server.tables['exercises']!.removeWhere((e) => e['id'] == 'ex-1');
    await releaseLanded(t, x);
    expect(server.readsBy(memberA, _queue), before,
        reason: "nothing read under Y's own review");
    await releaseLanded(t, y);
    expect(server.readsBy(memberA, _queue), before + 2,
        reason: "Y once its review settled, and X hearing Y's review");
    expect(find.text('Muscle Up'), findsOneWidget,
        reason: 'the exercise still awaiting review is the one shown');
    expect(find.textContaining('Queue cleared'), findsNothing);
    await unmountLanded(t);
  });

  testWidgets('one listener per open queue, none after it closes', (t) async {
    await mountLanded(t, pages);
    expect(landedListenerCount, 0);
    await openPage(t, 'queue');
    expect(landedListenerCount, 1);
    await closePage(t);
    expect(landedListenerCount, 0);
    await unmountLanded(t);
  });
}
