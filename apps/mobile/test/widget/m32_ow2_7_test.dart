import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/presentation/content_review_queue_screen.dart';
import 'package:circle_fitness/features/exercise_database/presentation/intelligence_review_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · OW-2 · sweep_sec finding #7: the two review queues capture
// `owner = signedInUid()` before their write but, after it, checked only
// `mounted && _firstLoad.isCurrent(session)`. Both lag the auth client until
// the screen rebuilds. So when B signed in while A's write was out and it
// landed before the next frame, A's screen read again with B's token, into
// A's tree, which is never drawn again:
// - Review Queue `_act`: the queue (`_load`) when another copy's review had
//   landed meanwhile (`_readAfterAct`);
// - Knowledge Review `_act`: the attributes (`_ensureAttrs`), and
// - Knowledge Review `_finalize`: the queue (`_readHeldBack`) when another
//   copy's Finalize had landed meanwhile; a refused one was also said in the
//   dead tree.
// Now each asks `stoppedFor(owner, …)` right after the existing check, as
// M27R B1-F9 does. The refused Finalize is still recorded with its own error
// before that (M27T B3b-F1's order).
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// both are admins. No frame between the switch and the answer.
// HOW TO SEE IT FAIL: content_review_queue_screen.dart and
// intelligence_review_screen.dart at 58e9fac (logs eng_ow2_7_before.*).

// OW-2 fix round 1:
// - QA finding 1: a refused Finalize after the switch showed its SnackBar
//   into the old tree, but nothing drawn later can show that (the next frame
//   replaces the tree). [_SaidSpy] records every showSnackBar call when it is
//   made, frame or no frame, and the refused-Finalize test asserts on it
//   BEFORE any frame. HOW TO SEE IT FAIL: comment out the `_finalize` stop.
// - UX finding 2: a stop returned before `_acting` / `_busy` was cleared.
//   Under AccountScope A -> B -> A remounts the screen on the next frame;
//   with no AccountScope (no frame while B is in) the same State is kept for
//   A and its buttons stayed disabled for good. Those tests mount WITHOUT
//   AccountScope. HOW TO SEE IT FAIL: drop the flag clears in the stops.

/// Every SnackBar a screen says through it, recorded when it is said.
final _said = <String>[];

class _SaidSpy extends ScaffoldMessenger {
  const _SaidSpy({required super.child});
  @override
  ScaffoldMessengerState createState() => _SaidSpyState();
}

class _SaidSpyState extends ScaffoldMessengerState {
  @override
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason> showSnackBar(
      SnackBar snackBar,
      {AnimationStyle? snackBarAnimationStyle}) {
    final c = snackBar.content;
    _said.add(c is Text ? (c.data ?? '') : c.toString());
    return super.showSnackBar(snackBar,
        snackBarAnimationStyle: snackBarAnimationStyle);
  }
}

/// The landed app with no AccountScope: nothing is remounted on a switch.
Future<void> mountBare(WidgetTester t, Map<String, Widget Function()> pages) async {
  t.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(1200, 4000);
  addTearDown(t.view.reset);
  await t.runAsync(() => signInAs(memberA));
  await t.pumpWidget(ProviderScope(child: LandedApp(pages: pages)));
  await settleReal(t);
  expect(find.text('BASE'), findsOneWidget, reason: 'premise');
}

const _queueFn = 'intelligence_review_queue';
const _attrsFn = 'attribute_review_state';

bool _contentQueue(Sent s) =>
    s.table == 'exercises' && s.query.contains('content_status=in.');

bool _contentReview(Sent s) => s.table == 'review_exercise_content';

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
    _said.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'admin'},
    ];
    server.tables['exercises'] = [
      for (final (id, name) in [('ex-1', 'Hip Hinge'), ('ex-2', 'Muscle Up')])
        {
          'id': id,
          'name': name,
          'muscle_group': 'Hamstrings',
          'content_status': 'ai_generated',
          'ai_confidence': 72,
        }
    ];
    server.answers[_queueFn] = [
      for (final (id, name) in [('ex-1', 'Goblet Squat'), ('ex-2', 'Lunge')])
        {
          'exercise_id': id,
          'name': name,
          'confidence': 70,
          'low_conf_count': 1,
          'status': 'ai_generated',
        }
    ];
    server.answers[_attrsFn] = {
      'fatigue_cost': {'confidence': 60, 'review_status': 'pending'},
    };
    server.answers['finalize_intelligence'] = 'approved';
  });
  tearDown(resetFailureSink);

  final pages = {
    'queue': () => const ContentReviewQueueScreen(),
    'review': () => const _SaidSpy(child: IntelligenceReviewScreen()),
  };

  Future<void> shows(WidgetTester t, String text) =>
      pumpUntil(t, () => find.text(text).evaluate().isNotEmpty,
          what: '"$text" on screen');

  /// Holds the first request [match] accepts from now on, and only that one.
  HeldWrite holdFirst(bool Function(Sent) match) {
    final mark = server.log.length;
    Sent? first;
    return HeldWrite(server, (s) {
      if (first == null && match(s) && server.log.indexOf(s) >= mark) first = s;
      return identical(s, first);
    });
  }

  Future<void> releaseNoFrame(WidgetTester t, HeldWrite w) async {
    w.gate.complete();
    for (var i = 0; i < 400 && !w.answered; i++) {
      await settleNoFrame(t, rounds: 1);
    }
    expect(w.answered, isTrue, reason: 'premise: the write was answered');
    await settleNoFrame(t, rounds: 12);
  }

  int calls(String who, String fn) =>
      server.log.where((s) => s.who == who && s.table == fn).length;

  bool stopped(String origin) => reported.any((f) =>
      f.origin == origin &&
      '${f.error}'.contains('the signed-in account changed'));

  Future<void> switchToBNoFrame(WidgetTester t, String title) async {
    await switchNoFrame(t, memberB);
    expect(find.text(title), findsWidgets,
        reason: "premise: A's screen is still mounted (no frame)");
    expect(Supabase.instance.client.auth.currentUser?.id, memberB,
        reason: 'premise: B is signed in');
  }

  // ── Review Queue `_act` ──────────────────────────────────────────────

  /// X (below) and Y (on top) each have a review out; X's lands while A is
  /// signed in, so Y will read the queue again once its own review settles.
  Future<HeldWrite> queueWithReadAfterAct(WidgetTester t) async {
    await mountLanded(t, pages);
    await openPage(t, 'queue');
    await shows(t, 'Hip Hinge');
    final x = holdFirst(_contentReview);
    await t.tap(find.text('Approve'));
    await pumpUntil(t, () => x.out, what: "X's review is out");
    await pushAgain(t, 'queue');
    await shows(t, 'Hip Hinge');
    final y = holdFirst(_contentReview);
    await t.tap(find.text('Approve'));
    await pumpUntil(t, () => y.out, what: "Y's review is out");
    await releaseLanded(t, x);
    return y;
  }

  testWidgets(
      'THE defect (Review Queue): Y\'s review lands after B signed in, the old '
      'tree still mounted: the queue is not read as B, and the stop is '
      'recorded', (t) async {
    final y = await queueWithReadAfterAct(t);
    final ofA = server.readsBy(memberA, _contentQueue);
    final ofB = server.readsBy(memberB, _contentQueue);
    await switchToBNoFrame(t, 'Review Queue');
    await releaseNoFrame(t, y);
    expect(server.readsBy(memberB, _contentQueue), ofB,
        reason: "THE defect (#7): A's queue re-read itself with B's token");
    expect(server.readsBy(memberA, _contentQueue), ofA);
    expect(stopped('ContentReviewQueue._act'), isTrue,
        reason: 'the stop is recorded, as stoppedFor does elsewhere');
    await settleReal(t);
    expect(find.text('Hip Hinge'), findsNothing,
        reason: "nothing of A's is drawn in B's tree");
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'control (Review Queue): no switch, no frame: Y reads the queue as A '
      'once when its review lands', (t) async {
    final y = await queueWithReadAfterAct(t);
    final ofA = server.readsBy(memberA, _contentQueue);
    await releaseNoFrame(t, y);
    expect(server.readsBy(memberA, _contentQueue), ofA + 2,
        reason: "Y's held-back read and X hearing Y's review (as the M27 "
            'D-02 REVIEW_B2 F2 test counts them), sent without a frame');
    expect(server.readsBy(memberB, _contentQueue), 0);
    expect(stopped('ContentReviewQueue._act'), isFalse);
    await unmountLanded(t);
  });

  testWidgets(
      'A -> B -> A (Review Queue), no frame while B is in, no AccountScope '
      '(the same State kept): its buttons are not left disabled for A',
      (t) async {
    await mountBare(t, pages);
    await openPage(t, 'queue');
    await shows(t, 'Hip Hinge');
    final screen = t.state(find.byType(ContentReviewQueueScreen));
    final w = holdA(server, 'POST', 'review_exercise_content');
    await t.tap(find.text('Approve'));
    await pumpUntil(t, () => w.out, what: 'the review is out');
    await switchToBNoFrame(t, 'Review Queue');
    await releaseNoFrame(t, w);
    expect(stopped('ContentReviewQueue._act'), isTrue,
        reason: 'premise: stopped while B was in');
    await switchNoFrame(t, memberA);
    await settleReal(t);
    expect(identical(t.state(find.byType(ContentReviewQueueScreen)), screen),
        isTrue, reason: 'premise: the same State, not a new screen');
    final before = server.log.where(_contentReview).length;
    expect(before, 1, reason: 'premise: the one review so far');
    await t.tap(find.text('Approve'));
    await settleReal(t);
    expect(server.log.where((s) => _contentReview(s) && s.who == memberA),
        hasLength(before + 1),
        reason: 'UX finding 2: the stop left the review buttons disabled');
    expect(server.log.where((s) => s.who == memberB && _contentReview(s)),
        isEmpty);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  // ── Knowledge Review `_act` ──────────────────────────────────────────

  Future<HeldWrite> attributeReviewOut(WidgetTester t, {bool bare = false}) async {
    await (bare ? mountBare(t, pages) : mountLanded(t, pages));
    await openPage(t, 'review');
    await shows(t, 'Goblet Squat');
    await shows(t, 'pending');
    final w = holdA(server, 'POST', 'review_attribute');
    await t.tap(find.text('Approve'));
    await pumpUntil(t, () => w.out, what: 'the attribute review is out');
    return w;
  }

  testWidgets(
      'THE defect (Knowledge Review, attribute): it lands after B signed in: '
      'the attributes are not read as B, and the stop is recorded',
      (t) async {
    final w = await attributeReviewOut(t);
    final ofA = calls(memberA, _attrsFn);
    await switchToBNoFrame(t, 'Knowledge Review');
    await releaseNoFrame(t, w);
    expect(calls(memberB, _attrsFn), 0,
        reason: "THE defect (#7): A's screen read the attributes with B's "
            'token');
    expect(calls(memberA, _attrsFn), ofA);
    expect(stopped('IntelligenceReview._act'), isTrue);
    await settleReal(t);
    expect(find.text('Goblet Squat'), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'control (Knowledge Review, attribute): no switch, no frame: the '
      'attributes are read again as A once', (t) async {
    final w = await attributeReviewOut(t);
    final ofA = calls(memberA, _attrsFn);
    await releaseNoFrame(t, w);
    expect(calls(memberA, _attrsFn), ofA + 1);
    expect(calls(memberB, _attrsFn), 0);
    expect(stopped('IntelligenceReview._act'), isFalse);
    await unmountLanded(t);
  });

  testWidgets(
      'A -> B -> A (Knowledge Review), no frame while B is in, no AccountScope '
      '(the same State kept): its buttons are not left disabled for A',
      (t) async {
    final w = await attributeReviewOut(t, bare: true);
    final screen = t.state(find.byType(IntelligenceReviewScreen));
    await switchToBNoFrame(t, 'Knowledge Review');
    await releaseNoFrame(t, w);
    expect(stopped('IntelligenceReview._act'), isTrue,
        reason: 'premise: stopped while B was in');
    await switchNoFrame(t, memberA);
    await settleReal(t);
    expect(identical(t.state(find.byType(IntelligenceReviewScreen)), screen),
        isTrue, reason: 'premise: the same State, not a new screen');
    final before = calls(memberA, 'review_attribute');
    expect(before, 1, reason: 'premise: the one review so far');
    await t.tap(find.text('Approve'));
    await settleReal(t);
    expect(calls(memberA, 'review_attribute'), before + 1,
        reason: 'UX finding 2: the stop left the review buttons disabled');
    expect(calls(memberB, 'review_attribute'), 0);
    expect(_said, isEmpty, reason: 'nothing said');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  // ── Knowledge Review `_finalize` ─────────────────────────────────────

  /// X (below) and Y (on top) each have a Finalize out; X's lands while A is
  /// signed in, so Y reads the queue again once its own settles.
  Future<HeldWrite> finalizeWithQueueAgain(WidgetTester t) async {
    await mountLanded(t, pages);
    await openPage(t, 'review');
    await shows(t, 'Goblet Squat');
    final x = holdFirst((s) => s.table == 'finalize_intelligence');
    await t.tap(find.text('Finalize profile'));
    await pumpUntil(t, () => x.out, what: "X's Finalize is out");
    await pushAgain(t, 'review');
    await shows(t, 'Goblet Squat');
    final y = holdFirst((s) => s.table == 'finalize_intelligence');
    await t.tap(find.text('Finalize profile'));
    await pumpUntil(t, () => y.out, what: "Y's Finalize is out");
    await releaseLanded(t, x);
    return y;
  }

  testWidgets(
      'THE defect (Knowledge Review, Finalize): Y\'s Finalize lands after B '
      'signed in: the queue is not read as B, and the stop is recorded',
      (t) async {
    final y = await finalizeWithQueueAgain(t);
    final ofA = calls(memberA, _queueFn);
    await switchToBNoFrame(t, 'Knowledge Review');
    await releaseNoFrame(t, y);
    expect(calls(memberB, _queueFn), 0,
        reason: "THE defect (#7): A's screen read the queue with B's token");
    expect(calls(memberA, _queueFn), ofA);
    expect(stopped('IntelligenceReview._finalize'), isTrue);
    await settleReal(t);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'THE defect (Knowledge Review, refused Finalize): refused after B signed '
      'in: still recorded with its own error first, then nothing more said '
      'or read, and the stop is recorded', (t) async {
    server.failing = (s) => s.table == 'finalize_intelligence';
    final y = await finalizeWithQueueAgain(t);
    reported.clear();
    expect(_said, hasLength(1),
        reason: "premise: X's refusal (A still signed in) was said");
    _said.clear();
    await switchToBNoFrame(t, 'Knowledge Review');
    await releaseNoFrame(t, y);
    // Before ANY frame: the next one replaces the old tree, and a SnackBar
    // said into it can no longer be seen (QA finding 1).
    expect(_said, isEmpty,
        reason: "THE defect (#7): Y's refusal was said into A's dead tree "
            'after B signed in');
    final origins = reported.map((f) => f.origin).toList();
    expect(origins, contains('IntelligenceReview.finalize'),
        reason: 'M27T B3b-F1: the refusal is still recorded');
    expect(stopped('IntelligenceReview._finalize'), isTrue);
    expect(origins.indexOf('IntelligenceReview.finalize'),
        lessThan(origins.indexOf('IntelligenceReview._finalize')),
        reason: 'recorded before the owner check, as before');
    expect(calls(memberB, _queueFn), 0);
    await settleReal(t);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'control (Knowledge Review, Finalize): no switch, no frame: Y reads the '
      'queue as A once', (t) async {
    final y = await finalizeWithQueueAgain(t);
    final ofA = calls(memberA, _queueFn);
    await releaseNoFrame(t, y);
    expect(calls(memberA, _queueFn), ofA + 2,
        reason: "Y's held-back read and X hearing Y's Finalize");
    expect(calls(memberB, _queueFn), 0);
    expect(stopped('IntelligenceReview._finalize'), isFalse);
    await unmountLanded(t);
  });

  testWidgets(
      "control (Knowledge Review, refused Finalize): no switch, no frame: Y's "
      'refusal is said once, before any frame (the spy sees it)', (t) async {
    server.failing = (s) => s.table == 'finalize_intelligence';
    final y = await finalizeWithQueueAgain(t);
    _said.clear();
    await releaseNoFrame(t, y);
    expect(_said, hasLength(1), reason: 'said when it is refused');
    expect(_said.single, startsWith("Couldn't finalize this profile"));
    expect(stopped('IntelligenceReview._finalize'), isFalse);
    await settleReal(t);
    await unmountLanded(t);
  });
}
