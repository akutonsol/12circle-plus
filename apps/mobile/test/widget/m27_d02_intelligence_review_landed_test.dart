import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/presentation/intelligence_review_screen.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · D-02, sweep rows #244 (`_act`, an attribute review) and #245
// (`_finalize`) of the Knowledge Review screen.
//
// A reviewer approves an attribute, or finalizes the profile; while the write
// is out the screen that made it goes (A -> B -> A, or closed) and a new copy
// is opened. It read the profile's attributes (or the queue) BEFORE the write
// landed and kept them until reopened: the screen that made the write reads
// only for itself (its attributes again; for a Finalize it moves on). Now that
// screen says the write landed and every other open copy reads again — the
// attributes of the profile it shows (intelligenceAttributes), or the queue
// (intelligenceReview) — once its role gate has let the member in; the newest
// read of each wins.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// both are admins. The queue and the attributes are RPCs (POST): counted by
// the function's name.
// HOW TO SEE IT FAIL: lib file from
// cplus-run/mission27/implementations/B3_d02_sites/before/; the REVIEW_B3 F5
// expectations (no re-read by a gone copy, a refused Finalize recorded after
// close) from cplus-run/mission27/implementations/B3b_review_fixes/before/.

typedef _Site = ({
  String tap,
  String write,
  String read,
  void Function() landed,
  String before,
  String after,
  int goneReads,
  int ownReads,
  String? origin,
});

const _queueFn = 'intelligence_review_queue';
const _attrsFn = 'attribute_review_state';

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
    server.answers[_queueFn] = [
      {
        'exercise_id': 'ex-1',
        'name': 'Goblet Squat',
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

  final pages = {'review': () => const IntelligenceReviewScreen()};

  /// Calls of the RPC [fn] by [who].
  int calls(String who, String fn) =>
      server.log.where((s) => s.who == who && s.table == fn).length;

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

  Future<void> openReview(WidgetTester t) async {
    await openPage(t, 'review');
    await shows(t, 'Goblet Squat');
    await shows(t, 'pending');
  }

  final sites = <String, _Site>{
    '#244 an attribute review': (
      tap: 'Approve',
      write: 'review_attribute',
      read: _attrsFn,
      landed: () => server.answers[_attrsFn] = {
            'fatigue_cost': {'confidence': 60, 'review_status': 'approved'},
          },
      before: 'pending',
      after: 'approved',
      // REVIEW_B3 F5: the copy that made it no longer reads the attributes
      // again once it is gone (it did, as whoever was signed in by then).
      goneReads: 0,
      ownReads: 1,
      origin: 'CustomExerciseService.reviewAttribute',
    ),
    '#245 finalize': (
      tap: 'Finalize profile',
      write: 'finalize_intelligence',
      read: _queueFn,
      landed: () => server.answers[_queueFn] = [],
      before: 'Goblet Squat',
      after: 'No profiles awaiting review',
      goneReads: 0,
      // It moves on to the next profile by itself, with no read.
      ownReads: 0,
      // REVIEW_B3 F5: the screen records a refused Finalize whether or not
      // it is still open (only while open, before); the service records
      // nothing.
      origin: 'IntelligenceReview.finalize',
    ),
  };

  for (final MapEntry(key: name, value: site) in sites.entries) {
    group(name, () {
      Future<HeldWrite> start(WidgetTester t) async {
        await mountLanded(t, pages);
        await openReview(t);
        final w = holdA(server, 'POST', site.write);
        await t.tap(find.text(site.tap));
        await pumpUntil(t, () => w.out, what: 'the write is out');
        return w;
      }

      testWidgets(
          'THE defect: A -> B -> A while the write is out, a new copy '
          'opened: it lands and the new copy reads again, once', (t) async {
        final w = await start(t);
        await switchAwayAndBack(t);
        await openReview(t);
        expect(find.text(site.before), findsOneWidget, reason: 'premise');
        final before = calls(memberA, site.read);
        final ofB = calls(memberB, site.read);
        site.landed();
        await releaseLanded(t, w);
        expect(calls(memberA, site.read), before + site.goneReads + 1,
            reason: 'one read by the new copy (and the gone copy its own)');
        expect(find.text(site.after), findsOneWidget,
            reason: 'the new copy shows it as it is after the write');
        expect(calls(memberB, site.read), ofB, reason: 'nothing for B');
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });

      testWidgets('closed and reopened while it is out: read again once',
          (t) async {
        final w = await start(t);
        await closePage(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openReview(t);
        final before = calls(memberA, site.read);
        site.landed();
        await releaseLanded(t, w);
        expect(calls(memberA, site.read), before + site.goneReads + 1);
        expect(find.text(site.after), findsOneWidget);
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });

      testWidgets(
          "control: A -> B while it is out, B opens the screen: B's copy "
          'reads nothing more, and nothing is read as A', (t) async {
        final w = await start(t);
        await switchTo(t, memberB);
        await openReview(t);
        expect(landedListenerCount, 2, reason: "premise: B's copy listens");
        final ofA = calls(memberA, site.read);
        final ofB = calls(memberB, site.read);
        await releaseLanded(t, w);
        expect(calls(memberA, site.read), ofA);
        // REVIEW_B3 F5: the gone copy reads nothing as B (its own re-read
        // of the attributes went out as B); B's copy adds nothing.
        expect(calls(memberB, site.read), ofB);
        await unmountLanded(t);
      });

      testWidgets(
          'control: no switch, the screen stays: read again only by itself',
          (t) async {
        final w = await start(t);
        final queue = calls(memberA, _queueFn);
        final attrs = calls(memberA, _attrsFn);
        site.landed();
        await releaseLanded(t, w);
        expect(
            calls(memberA, site.read) - (site.read == _queueFn ? queue : attrs),
            site.ownReads,
            reason: 'its own re-read; no second one from the signal');
        expect(calls(memberA, site.read == _queueFn ? _attrsFn : _queueFn),
            site.read == _queueFn ? attrs : queue,
            reason: 'nothing else read');
        expect(
            find.text(site.read == _queueFn
                ? 'Queue cleared — 1 profile finalized 🎉'
                : site.after),
            findsOneWidget);
        await unmountLanded(t);
      });

      testWidgets(
          'control: a refused write after the screen closed reads nothing',
          (t) async {
        server.failing = (s) => s.table == site.write;
        final w = await start(t);
        await closePage(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openReview(t);
        final before = calls(memberA, site.read);
        await releaseLanded(t, w);
        expect(calls(memberA, site.read), before,
            reason: 'nothing changed, so nothing to read again');
        expect(find.text(site.before), findsOneWidget);
        if (site.origin != null) {
          expect(reported.map((f) => f.origin), contains(site.origin),
              reason: 'the refusal is recorded');
        }
        await unmountLanded(t);
      });

      testWidgets(
          'the screen that made it is still mounted under a newer copy: the '
          'newer copy reads again once and shows it after the write',
          (t) async {
        final w = await start(t);
        await pushAgain(t, 'review');
        expect(landedListenerCount, 4,
            reason: 'premise: both copies are mounted');
        await shows(t, site.before);
        final before = calls(memberA, site.read);
        site.landed();
        await releaseLanded(t, w);
        expect(calls(memberA, site.read), before + site.ownReads + 1,
            reason: "the sender's own follow-up, and the newer copy once");
        expect(find.text(site.after), findsOneWidget,
            reason: 'the copy on screen shows it after the write');
        await unmountLanded(t);
      });

      testWidgets(
          "the new copy's own read is still out when the write lands: the "
          'newer read is the one shown', (t) async {
        final w = await start(t);
        await closePage(t);
        final first =
            holdFirst((s) => s.table == site.read && s.who == memberA);
        await openPage(t, 'review');
        await pumpUntil(t, () => first.out, what: "the new copy's read");
        site.landed();
        await releaseLanded(t, w);
        await shows(t, site.after);
        await releaseLanded(t, first);
        expect(find.text(site.after), findsOneWidget,
            reason: 'an older answer does not overwrite the newer one');
        expect(find.text(site.before), findsNothing);
        await unmountLanded(t);
      });
    });
  }

  testWidgets(
      "#245 the Finalize lands while the new copy's role gate is still shut: "
      'it reads once, after the gate opens', (t) async {
    await mountLanded(t, pages);
    await openReview(t);
    final w = holdA(server, 'POST', 'finalize_intelligence');
    await t.tap(find.text('Finalize profile'));
    await pumpUntil(t, () => w.out, what: 'the Finalize is out');
    await switchAwayAndBack(t);
    final profile =
        holdFirst((s) => s.table == 'user_profiles' && s.who == memberA);
    final before = calls(memberA, _queueFn);
    await openPage(t, 'review');
    await pumpUntil(t, () => profile.out, what: 'the role read');
    server.answers[_queueFn] = [];
    await releaseLanded(t, w);
    expect(calls(memberA, _queueFn), before,
        reason: 'nothing is read before the role is confirmed');
    await releaseLanded(t, profile);
    await shows(t, 'No profiles awaiting review');
    expect(calls(memberA, _queueFn), before + 1,
        reason: 'the first read, after the gate; no second one');
    await unmountLanded(t);
  });

  testWidgets(
      "REVIEW_B2 F2: another copy's Finalize lands while this copy's own "
      'Finalize is out: read once that one has settled, and the place in the '
      'queue is right', (t) async {
    server.answers[_queueFn] = [
      ...(server.answers[_queueFn] as List),
      {
        'exercise_id': 'ex-2',
        'name': 'Pallof Press',
        'confidence': 80,
        'low_conf_count': 0,
        'status': 'ai_generated',
      },
    ];
    await mountLanded(t, pages);
    await openReview(t);
    final x = holdFirst((s) => s.table == 'finalize_intelligence');
    await t.tap(find.text('Finalize profile'));
    await pumpUntil(t, () => x.out, what: "X's Finalize is out");
    await pushAgain(t, 'review');
    await shows(t, 'Goblet Squat');
    final y = holdFirst((s) => s.table == 'finalize_intelligence');
    await t.tap(find.text('Finalize profile'));
    await pumpUntil(t, () => y.out, what: "Y's Finalize is out");
    final before = calls(memberA, _queueFn);
    server.answers[_queueFn] = [
      (server.answers[_queueFn] as List).last,
    ];
    await releaseLanded(t, x);
    expect(calls(memberA, _queueFn), before,
        reason: "nothing read under Y's own Finalize");
    await releaseLanded(t, y);
    expect(calls(memberA, _queueFn), before + 2,
        reason: "Y once its Finalize settled, and X hearing Y's Finalize");
    expect(find.text('Pallof Press'), findsOneWidget,
        reason: 'the profile still awaiting review is the one shown');
    expect(find.textContaining('Queue cleared'), findsNothing);
    await unmountLanded(t);
  });

  testWidgets(
      "REVIEW_B2 F2: another copy's Finalize lands while this copy's attribute "
      'review is out: the queue is read once that review has settled',
      (t) async {
    await mountLanded(t, pages);
    await openReview(t);
    final x = holdFirst((s) => s.table == 'finalize_intelligence');
    await t.tap(find.text('Finalize profile'));
    await pumpUntil(t, () => x.out, what: "X's Finalize is out");
    await pushAgain(t, 'review');
    await shows(t, 'pending');
    final y = holdFirst((s) => s.table == 'review_attribute');
    await t.tap(find.text('Approve'));
    await pumpUntil(t, () => y.out, what: "Y's review is out");
    final before = calls(memberA, _queueFn);
    await releaseLanded(t, x);
    expect(calls(memberA, _queueFn), before,
        reason: "nothing read under Y's own review");
    await releaseLanded(t, y);
    expect(calls(memberA, _queueFn), before + 1,
        reason: 'Y reads the queue once its review settled');
    await unmountLanded(t);
  });

  testWidgets(
      "REVIEW_B2 F2: another copy's attribute review lands while this copy's "
      'own one is out: no read under it; its own read again covers it',
      (t) async {
    await mountLanded(t, pages);
    await openReview(t);
    final x = holdFirst((s) => s.table == 'review_attribute');
    await t.tap(find.text('Approve'));
    await pumpUntil(t, () => x.out, what: "X's review is out");
    await pushAgain(t, 'review');
    await shows(t, 'pending');
    final y = holdFirst((s) => s.table == 'review_attribute');
    await t.tap(find.text('Approve'));
    await pumpUntil(t, () => y.out, what: "Y's review is out");
    final before = calls(memberA, _attrsFn);
    server.answers[_attrsFn] = {
      'fatigue_cost': {'confidence': 60, 'review_status': 'approved'},
    };
    await releaseLanded(t, x);
    expect(calls(memberA, _attrsFn), before + 1,
        reason: "X's own read again; nothing by Y under its own review");
    await releaseLanded(t, y);
    expect(calls(memberA, _attrsFn), before + 3,
        reason: "Y's own read again, and X (below) hearing Y's review; no "
            'second read by Y for the signal it held back');
    expect(find.text('approved'), findsOneWidget);
    await unmountLanded(t);
  });

  testWidgets(
      "REVIEW_B3 F1: another copy's attribute review lands while this copy's "
      'own one is out and is refused: the attributes are read once that one '
      'has settled, and show the landed review', (t) async {
    await mountLanded(t, pages);
    await openReview(t);
    final x = holdFirst((s) => s.table == 'review_attribute');
    await t.tap(find.text('Approve'));
    await pumpUntil(t, () => x.out, what: "X's review is out");
    await pushAgain(t, 'review');
    await shows(t, 'pending');
    // Y's review is refused (an answer is fixed when its request arrives).
    server.failing = (s) => s.table == 'review_attribute';
    final y = holdFirst((s) => s.table == 'review_attribute');
    await t.tap(find.text('Approve'));
    await pumpUntil(t, () => y.out, what: "Y's review is out");
    server.failing = (_) => false;
    final before = calls(memberA, _attrsFn);
    server.answers[_attrsFn] = {
      'fatigue_cost': {'confidence': 60, 'review_status': 'approved'},
    };
    await releaseLanded(t, x);
    expect(calls(memberA, _attrsFn), before + 1,
        reason: "X's own read again; nothing by Y under its own review");
    await releaseLanded(t, y);
    expect(calls(memberA, _attrsFn), before + 2,
        reason: 'Y reads the attributes once, for the signal it held back '
            '(its own review was refused: no own read again covers it)');
    expect(find.text('approved'), findsOneWidget,
        reason: "Y shows X's review, not what it read before");
    expect(find.text('pending'), findsNothing);
    await unmountLanded(t);
  });

  testWidgets('two listeners per open screen, none after it closes', (t) async {
    await mountLanded(t, pages);
    expect(landedListenerCount, 0);
    await openPage(t, 'review');
    expect(landedListenerCount, 2);
    await closePage(t);
    expect(landedListenerCount, 0);
    await unmountLanded(t);
  });
}
