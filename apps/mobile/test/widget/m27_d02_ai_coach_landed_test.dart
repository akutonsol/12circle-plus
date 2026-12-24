import 'dart:async';

import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/ai_coach/presentation/ai_coach_screen.dart';
import 'package:circle_fitness/features/coach/data/coach_relationship_service.dart'
    show AccountChangedError;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · D-02, sweep rows #73, #75, #76 (and #78, the helper #73
// calls): the member AI coach's style and memory cards.
//
// A member saves a coach style, or adds or removes a remembered fact; while
// the write is out the screen that made it goes (A -> B -> A, or closed), and
// a new copy of the screen is opened. The new copy read the style or the
// memories BEFORE the write landed, and kept them until reopened: the old
// card's own follow-up (showing the saved style; reading the memories again)
// sat behind `if (!mounted ...) return`. Now the card that made the write
// says it landed (sayLanded, from itself) and every other copy reads again
// (onLanded, skipping its own news).
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope).
// HOW TO SEE IT FAIL: lib file from
// cplus-run/mission27/implementations/B2_d02_sites/before/.

bool _persona(Sent s) => s.table == 'ai_profiles';
bool _memories(Sent s) => s.table == 'ai_memories';

/// One site: how its write starts (held), what its card reads, which request
/// is the write, what the server holds once it lands, and what a copy shows
/// then (and before).
typedef _Site = ({
  Future<HeldWrite> Function(WidgetTester) start,
  bool Function(Sent) reads,
  bool Function(Sent) write,
  void Function() landed,
  void Function(WidgetTester) showsLanded,
  void Function(WidgetTester) showsBefore,
  int ownReads,
  int refusedReads,
});

void main() {
  final server = LandedServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  Map<String, Object?> persona(String uid, String style) => {
        'user_id': uid,
        'coach_persona': {'name': 'Nova', 'style': style}
      };
  Map<String, Object?> memory(String uid, String id, String content) =>
      {'id': id, 'user_id': uid, 'kind': 'injury', 'content': content};

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['ai_profiles'] = [
      persona(memberA, 'calm'),
      persona(memberB, 'calm'),
    ];
    server.tables['ai_memories'] = [
      memory(memberA, 'mem-a', 'left knee'),
      memory(memberB, 'mem-b', 'left knee'),
    ];
  });
  tearDown(resetFailureSink);

  final pages = {'coach': () => const AICoachScreen()};

  Future<void> openCoach(WidgetTester t) async {
    await mountLanded(t, pages);
    await openPage(t, 'coach');
    expect(find.text('COACH STYLE'), findsOneWidget, reason: 'premise');
    expect(find.text('left knee'), findsOneWidget, reason: 'premise');
  }

  bool chosen(WidgetTester t, String label) =>
      t
          .widget<Semantics>(find.byWidgetPredicate((w) =>
              w is Semantics && w.properties.label == 'Coach style: $label'))
          .properties
          .selected ==
      true;

  final sites = <String, _Site>{
    '#73 style': (
      start: (t) async {
        await openCoach(t);
        final w = holdA(server, 'POST', 'ai_profiles');
        await t.tap(find.text('Tough Love'));
        await pumpUntil(t, () => w.out, what: 'the style save is out');
        return w;
      },
      reads: _persona,
      write: (s) => s.method == 'POST' && _persona(s),
      landed: () => server.tables['ai_profiles'] = [
            persona(memberA, 'tough_love'),
            persona(memberB, 'calm'),
          ],
      showsLanded: (t) => expect(chosen(t, 'Tough Love'), isTrue,
          reason: 'the saved style is shown as chosen'),
      showsBefore: (t) => expect(chosen(t, 'Calm'), isTrue),
      // The card shows a saved style itself (no read); a refused one is
      // not shown, and nothing is read.
      ownReads: 0,
      refusedReads: 0,
    ),
    '#75 add memory': (
      start: (t) async {
        await openCoach(t);
        await t.tap(find.text('Add'));
        await settleReal(t);
        await t.enterText(
            find.descendant(
                of: find.byType(AlertDialog), matching: find.byType(TextField)),
            'hip thrusts');
        final w = holdA(server, 'POST', 'ai_memories');
        await t.tap(find.text('Save'));
        await pumpUntil(t, () => w.out, what: 'the add is out');
        // The dialog's closing animation (fake time) ends before going on.
        await pumpUntil(t, () => find.byType(AlertDialog).evaluate().isEmpty,
            what: 'the dialog is gone', step: const Duration(milliseconds: 50));
        return w;
      },
      reads: _memories,
      write: (s) => s.method == 'POST' && _memories(s),
      landed: () => server.tables['ai_memories']!
          .add(memory(memberA, 'mem-new', 'hip thrusts')),
      showsLanded: (t) => expect(find.text('hip thrusts'), findsOneWidget,
          reason: 'the added memory is shown'),
      showsBefore: (t) => expect(find.text('hip thrusts'), findsNothing),
      // The card reads its list again after an add, saved or not.
      ownReads: 1,
      refusedReads: 1,
    ),
    '#76 delete memory': (
      start: (t) async {
        await openCoach(t);
        final w = holdA(server, 'DELETE', 'ai_memories');
        await t.longPress(find.text('left knee'));
        await pumpUntil(t, () => w.out, what: 'the delete is out');
        return w;
      },
      reads: _memories,
      write: (s) => s.method == 'DELETE' && _memories(s),
      landed: () => server.tables['ai_memories']!
          .removeWhere((m) => m['user_id'] == memberA),
      showsLanded: (t) => expect(find.text('left knee'), findsNothing,
          reason: 'the removed memory is gone'),
      showsBefore: (t) => expect(find.text('left knee'), findsOneWidget),
      ownReads: 1,
      refusedReads: 1,
    ),
  };

  for (final MapEntry(key: name, value: site) in sites.entries) {
    final reads = site.reads;
    group(name, () {
      testWidgets(
          'THE defect: A -> B -> A while the write is out, a new screen '
          'opened: it lands and the new card reads again once', (t) async {
        final w = await site.start(t);
        await switchAwayAndBack(t);
        await openPage(t, 'coach');
        site.showsBefore(t);
        final before = server.readsBy(memberA, reads);
        final ofB = server.readsBy(memberB, reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, reads), before + 1);
        site.showsLanded(t);
        expect(server.readsBy(memberB, reads), ofB, reason: 'nothing for B');
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });

      testWidgets('closed and reopened while the write is out: read again once',
          (t) async {
        final w = await site.start(t);
        await closePage(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openPage(t, 'coach');
        site.showsBefore(t);
        final before = server.readsBy(memberA, reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, reads), before + 1);
        site.showsLanded(t);
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });

      testWidgets(
          "control: A -> B while it is out, B opens the screen: B's cards "
          'read nothing more, and nothing is read as A', (t) async {
        final w = await site.start(t);
        await switchTo(t, memberB);
        await openPage(t, 'coach');
        expect(landedListenerCount, 2, reason: "premise: B's cards listen");
        final ofA = server.readsBy(memberA, reads);
        final ofB = server.readsBy(memberB, reads);
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, reads), ofA);
        expect(server.readsBy(memberB, reads), ofB);
        await unmountLanded(t);
      });

      testWidgets(
          'control: no switch, the screen stays: only its own follow-up',
          (t) async {
        final w = await site.start(t);
        final before = server.readsBy(memberA, reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, reads), before + site.ownReads,
            reason: 'its own follow-up; no second read from the signal');
        site.showsLanded(t);
        await unmountLanded(t);
      });

      testWidgets(
          'control: a refused write after the screen closed: read again only '
          'where the card itself would have', (t) async {
        server.failing = site.write;
        final w = await site.start(t);
        await closePage(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openPage(t, 'coach');
        final before = server.readsBy(memberA, reads);
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, reads), before + site.refusedReads);
        site.showsBefore(t);
        expect(reported, isNotEmpty, reason: 'the refusal is recorded');
        await unmountLanded(t);
      });

      testWidgets(
          'REVIEW_B2 F1: the card that made the write is still mounted under '
          'a newer copy: the newer copy reads again once and shows it',
          (t) async {
        final w = await site.start(t);
        await pushAgain(t, 'coach');
        expect(landedListenerCount, 4,
            reason: 'premise: both copies (two cards each) are mounted');
        site.showsBefore(t);
        final before = server.readsBy(memberA, reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, reads), before + site.ownReads + 1,
            reason: "the sender's own follow-up, and the newer copy once");
        site.showsLanded(t);
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });
    });
  }

  testWidgets(
      "#73 the new card's own read is still out when the style lands: the "
      'read the signal starts wins, the older answer is dropped', (t) async {
    final w = await sites['#73 style']!.start(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    // Only the new card's first read is held (answered as it was when it
    // arrived: before the style landed).
    final mark = server.log.length;
    bool isRead(Sent s) => s.method == 'GET' && _persona(s);
    final first = holdA(server, 'GET', 'ai_profiles',
        where: (s) =>
            identical(s, server.log.skip(mark).where(isRead).firstOrNull));
    await openPage(t, 'coach');
    expect(first.out, isTrue, reason: "premise: the new card's read is out");
    final before = server.readsBy(memberA, _persona);
    server.tables['ai_profiles'] = [
      persona(memberA, 'tough_love'),
      persona(memberB, 'calm'),
    ];
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _persona), before + 1);
    expect(chosen(t, 'Tough Love'), isTrue, reason: 'the newer read shown');
    await releaseLanded(t, first);
    expect(chosen(t, 'Tough Love'), isTrue,
        reason: 'the older answer (Calm) landing later is not applied');
    await unmountLanded(t);
  });

  /// Holds the next [method] on [table] sent by A from now on, and only it.
  HeldWrite holdOne(String method, String table) {
    final mark = server.log.length;
    bool same(Sent s) =>
        s.method == method && s.table == table && s.who == memberA;
    return holdA(server, method, table,
        where: (s) =>
            identical(s, server.log.skip(mark).where(same).firstOrNull));
  }

  /// Copy X saves Tough Love (held) and closes; copy Y is opened (Calm).
  Future<HeldWrite> xSavesThenYOpens(WidgetTester t) async {
    await openCoach(t);
    final x = holdOne('POST', 'ai_profiles');
    await t.tap(find.text('Tough Love'));
    await pumpUntil(t, () => x.out, what: "X's style save is out");
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: copy X is gone');
    await openPage(t, 'coach');
    expect(chosen(t, 'Calm'), isTrue, reason: 'premise: Y read before');
    return x;
  }

  void stored(String style) => server.tables['ai_profiles'] = [
        persona(memberA, style),
        persona(memberB, 'calm'),
      ];

  testWidgets(
      "REVIEW_B2 F2 (#73): another copy's style lands while this card's own "
      'save is out: it is read after that save, and the card shows the '
      'style stored', (t) async {
    final x = await xSavesThenYOpens(t);
    final y = holdOne('POST', 'ai_profiles');
    await t.tap(find.text('Scientific'));
    await pumpUntil(t, () => y.out, what: "Y's style save is out");
    final before = server.readsBy(memberA, _persona);
    stored('tough_love'); // X's save landed
    await releaseLanded(t, x);
    expect(server.readsBy(memberA, _persona), before,
        reason: 'not read while its own save is out');
    expect(chosen(t, 'Scientific'), isTrue);
    stored('scientific'); // Y's save landed after X's
    await releaseLanded(t, y);
    expect(server.readsBy(memberA, _persona), before + 1,
        reason: 'read once, after its own save');
    expect(chosen(t, 'Scientific'), isTrue, reason: 'the style stored');
    await unmountLanded(t);
  });

  testWidgets(
      "REVIEW_B2 F2 (#73): this card's read is still out when its own save "
      'starts: that answer (from before the save) is not shown over it, '
      'even when it comes after the save', (t) async {
    final x = await xSavesThenYOpens(t);
    stored('tough_love'); // X's save landed
    final read = holdOne('GET', 'ai_profiles');
    await releaseLanded(t, x);
    expect(read.out, isTrue, reason: "premise: Y's read for X's style is out");
    final y = holdOne('POST', 'ai_profiles');
    await t.tap(find.text('Scientific'));
    await pumpUntil(t, () => y.out, what: "Y's style save is out");
    stored('scientific'); // Y's save landed after X's
    await releaseLanded(t, y);
    expect(chosen(t, 'Scientific'), isTrue);
    await releaseLanded(t, read); // answered: Tough Love, from before Y's save
    expect(chosen(t, 'Scientific'), isTrue,
        reason: 'the older answer is not applied; the style stored is shown');
    await unmountLanded(t);
  });

  testWidgets(
      "REVIEW_B2 F4 (#76): the new card's own read is still out when the "
      'delete lands: the read the signal starts wins, the older answer is '
      'dropped', (t) async {
    final w = await sites['#76 delete memory']!.start(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    // Only the new card's first read is held (answered as it was when it
    // arrived: before the delete landed).
    final first = holdOne('GET', 'ai_memories');
    await openPage(t, 'coach');
    expect(first.out, isTrue, reason: "premise: the new card's read is out");
    final before = server.readsBy(memberA, _memories);
    server.tables['ai_memories']!.removeWhere((m) => m['user_id'] == memberA);
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _memories), before + 1);
    expect(find.text('left knee'), findsNothing, reason: 'the newer read');
    await releaseLanded(t, first);
    expect(find.text('left knee'), findsNothing,
        reason: 'the older answer (left knee) landing later is not applied');
    await unmountLanded(t);
  });

  testWidgets(
      "REVIEW_B2 F6 (#76): a delete on A's card that starts after B signed "
      "in (no frame yet) is refused, and is no news for B's screens",
      (t) async {
    await openCoach(t);
    await switchNoFrame(t, memberB);
    var heard = 0;
    final ofB = onLanded(LandedData.aiCoachMemory, () => heard++);
    // Cancelled even when an expectation below fails (no listener left over
    // for the next test).
    addTearDown(() => unawaited(ofB.cancel()));
    // A's card is still drawn (no frame): its chip's long press.
    t
        .widget<GestureDetector>(find
            .ancestor(
                of: find.text('left knee'),
                matching: find.byType(GestureDetector))
            .first)
        .onLongPress!();
    await settleNoFrame(t);
    // REVIEW_B2b F3: the refusal itself (A's card, B signed in), not any
    // failure recorded on the way.
    expect(
        reported.where((f) =>
            f.origin == 'AICoachService.deleteMemory' &&
            f.error is AccountChangedError),
        hasLength(1),
        reason: 'premise: the delete was refused');
    expect(heard, 0, reason: "announced for A's card, and A is not signed in");
    // Not awaited: its future is the root zone's, outside the test's fake
    // time (awaiting it here left the next pump waiting for ever).
    unawaited(ofB.cancel());
    await settleReal(t);
    await unmountLanded(t);
  });

  testWidgets(
      "REVIEW_B2 F6 (#75): an add on A's card that goes on after B signed "
      "in (no frame yet) is refused, and is no news for B's screens",
      (t) async {
    await openCoach(t);
    await t.tap(find.text('Add'));
    await settleReal(t);
    await t.enterText(
        find.descendant(
            of: find.byType(AlertDialog), matching: find.byType(TextField)),
        'hip thrusts');
    await settleReal(t);
    await switchNoFrame(t, memberB);
    var heard = 0;
    final ofB = onLanded(LandedData.aiCoachMemory, () => heard++);
    // Cancelled even when an expectation below fails (no listener left over
    // for the next test).
    addTearDown(() => unawaited(ofB.cancel()));
    // A's dialog is still drawn (no frame): its Save.
    t.widget<TextButton>(find.widgetWithText(TextButton, 'Save')).onPressed!();
    await settleNoFrame(t);
    // REVIEW_B2b F3: the refusal itself (A's card, B signed in), not any
    // failure recorded on the way.
    expect(
        reported.where((f) =>
            f.origin == 'AICoachService.addMemory' &&
            f.error is AccountChangedError),
        hasLength(1),
        reason: 'premise: the add was refused');
    expect(heard, 0, reason: "announced for A's card, and A is not signed in");
    // Not awaited: its future is the root zone's, outside the test's fake
    // time (awaiting it here left the next pump waiting for ever).
    unawaited(ofB.cancel());
    await settleReal(t);
    await unmountLanded(t);
  });

  testWidgets('one listener per card of an open screen, none after it closes',
      (t) async {
    await mountLanded(t, pages);
    expect(landedListenerCount, 0);
    await openPage(t, 'coach');
    expect(landedListenerCount, 2,
        reason: 'the style card and the memory card');
    await closePage(t);
    expect(landedListenerCount, 0);
    await unmountLanded(t);
  });
}
