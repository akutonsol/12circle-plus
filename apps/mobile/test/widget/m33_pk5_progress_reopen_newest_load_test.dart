import 'dart:convert';

import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/landed_progress_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 33 · PK-5 · D8 (S1 survey; M27R QA note 6, the B3b-F8 class):
// Progress's "Couldn't load some of your photos" Try again (`_reopenPhotos`).
//
// Its busy flag `_reopeningPhotos` was cleared when ITS `_loadData` settled,
// even when a newer load (a landed signal's) had superseded it and was still
// out: the card's Try again was enabled again while the photos were still
// loading. Now the flag clears only once the newest load has settled (the
// `_loadOut` chain `_refresh` already follows), and only for the reopen that
// set it (an account switch clears it on its own).
//
// MOCKED: support/landed_screens.dart (real auth, AccountScope);
// support/landed_progress_server.dart (per-path photo signing). The opening
// load's sign request is refused, so every Day-1 side is unopened and the
// card shows. Loads are held one at a time (the first profile read after a
// mark).
// HOW TO SEE IT FAIL: progress_screen.dart at 4855354 (log eng_pk5_before2.*).

/// Holds the next request [match] accepts, and only that one.
HeldWrite _next(LandedServer server, bool Function(Sent) match) {
  final mark = server.log.length;
  Sent? first;
  return HeldWrite(server, (s) {
    if (first == null && match(s) && server.log.indexOf(s) >= mark) first = s;
    return identical(s, first);
  });
}

/// Progress: every load STARTED (its first query).
bool _progressRead(Sent s) =>
    s.method == 'GET' &&
    s.table == 'user_profiles' &&
    s.query.contains('weight_goal_kg');

/// [ProgressLandedServer] that refuses the photo sign request (a 500) while
/// [refuseSign] is set (that server answers every sign itself, so `failing`
/// does not reach it). Decided when the request arrives.
class _Server extends ProgressLandedServer {
  bool refuseSign = false;

  @override
  void reset() {
    super.reset();
    refuseSign = false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final refuse = refuseSign;
    final answer = await super.send(request);
    if (refuse && request.url.path.contains('/object/sign/')) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(
              jsonEncode({'statusCode': '500', 'error': 'refused',
                  'message': 'refused'}))),
          500,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    return answer;
  }
}

void main() {
  final reported = <AppFailure>[];
  final server = _Server();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      {'id': memberA, 'weight_kg': 91.1, 'weight_goal_kg': 81.5},
    ];
    server.tables['weight_logs'] = [];
    server.tables['body_measurements'] = [];
    server.tables['progress_photo_logs'] = [];
  });
  tearDown(resetFailureSink);

  final pages = {'progress': () => const ProgressScreen(initialTab: 2)};
  final notice = find.byType(SectionLoadFailure);
  SectionLoadFailure card(WidgetTester t) =>
      t.widget<SectionLoadFailure>(notice);

  /// Opened on Photos with the sign request refused: the card, not busy.
  Future<void> openUnopened(WidgetTester t) async {
    server.refuseSign = true;
    await mountLanded(t, pages);
    await openPage(t, 'progress');
    await pumpUntil(t, () => notice.evaluate().isNotEmpty, what: 'the card');
    await settleReal(t);
    expect(find.text("Couldn't load some of your photos"), findsOneWidget,
        reason: 'premise: the photos could not be opened');
    expect(card(t).busy, isFalse, reason: 'premise: not reopening yet');
    server.refuseSign = false;
  }

  Future<HeldWrite> tapReopen(WidgetTester t) async {
    final reopen = _next(server, _progressRead);
    await t.ensureVisible(find.text('Try again'));
    await t.pump();
    await t.tap(find.text('Try again'));
    await pumpUntil(t, () => reopen.out, what: "the reopen's load");
    await t.pump();
    expect(card(t).busy, isTrue, reason: 'premise: busy while out');
    return reopen;
  }

  testWidgets(
      "THE defect: a landed signal supersedes the reopen's load and that load "
      'is answered first: the card stays busy until the newer load is in',
      (t) async {
    await openUnopened(t);
    final reopen = await tapReopen(t);
    final newer = _next(server, _progressRead);
    sayLanded(LandedData.progress, memberA);
    await pumpUntil(t, () => newer.out, what: 'the newer load');
    await releaseLanded(t, reopen);
    expect(notice, findsOneWidget,
        reason: 'premise: the superseded load is not applied');
    expect(card(t).busy, isTrue,
        reason: 'THE defect (D8): Try again was enabled again while the '
            'newest load was still out');
    final before = server.readsBy(memberA, _progressRead);
    // Busy, the button is labelled otherwise: tap it by type.
    await t.tap(find.descendant(of: notice, matching: find.byType(TextButton)),
        warnIfMissed: false);
    await settleReal(t);
    expect(server.readsBy(memberA, _progressRead), before,
        reason: 'a busy Try again reads nothing more');
    await releaseLanded(t, newer);
    expect(notice, findsNothing,
        reason: 'the newest load opened the photos: card and busy gone');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'control: a reopen nothing supersedes ends busy when it is answered',
      (t) async {
    await openUnopened(t);
    server.refuseSign = true; // it fails again: the card stays
    final reopen = await tapReopen(t);
    await releaseLanded(t, reopen);
    expect(notice, findsOneWidget);
    expect(card(t).busy, isFalse,
        reason: 'it failed again: the card is back, not busy');
    await unmountLanded(t);
  });

  testWidgets(
      'control: once the newest load is in (it fails again), the card is not '
      'busy and Try again reads again', (t) async {
    await openUnopened(t);
    final reopen = await tapReopen(t);
    server.refuseSign = true; // the newer load's sign fails
    final newer = _next(server, _progressRead);
    sayLanded(LandedData.progress, memberA);
    await pumpUntil(t, () => newer.out, what: 'the newer load');
    await releaseLanded(t, newer);
    expect(card(t).busy, isTrue,
        reason: "the reopen's own load is still out");
    await releaseLanded(t, reopen);
    expect(notice, findsOneWidget);
    expect(card(t).busy, isFalse);
    final before = server.readsBy(memberA, _progressRead);
    await t.ensureVisible(find.text('Try again'));
    await t.pump();
    await t.tap(find.text('Try again'));
    await settleReal(t);
    expect(server.readsBy(memberA, _progressRead), before + 1);
    await unmountLanded(t);
  });

  // Fix round 1 (lead's mutant PK5-M2: the wait loop replaced by
  // "await out; break;"). The reopen's load is superseded TWICE: a second
  // landed signal starts a third load while the flag is waiting on the
  // second. Busy until the newest (third) has settled.
  testWidgets(
      'superseded twice: a second landed signal starts a third load while the '
      'reopen waits on the second; the card stays busy until the third is in',
      (t) async {
    await openUnopened(t);
    final reopen = await tapReopen(t);
    final second = _next(server, _progressRead);
    sayLanded(LandedData.progress, memberA);
    await pumpUntil(t, () => second.out, what: 'the second load');
    await releaseLanded(t, reopen);
    expect(card(t).busy, isTrue,
        reason: "premise: waiting on the second load (the round-0 defect)");
    final third = _next(server, _progressRead);
    sayLanded(LandedData.progress, memberA);
    await pumpUntil(t, () => third.out, what: 'the third load');
    await releaseLanded(t, second);
    expect(notice, findsOneWidget,
        reason: 'premise: the second load was superseded, not applied');
    expect(card(t).busy, isTrue,
        reason: 'PK5-M2: the flag ended when the load it first waited on '
            'settled, while a newer (third) load was still out');
    final before = server.readsBy(memberA, _progressRead);
    await t.tap(find.descendant(of: notice, matching: find.byType(TextButton)),
        warnIfMissed: false);
    await settleReal(t);
    expect(server.readsBy(memberA, _progressRead), before,
        reason: 'a busy Try again reads nothing more');
    await releaseLanded(t, third);
    expect(notice, findsNothing,
        reason: 'the newest load opened the photos: card and busy gone');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  // Fix round 1 (lead's mutant PK5-M3: the `identical(_reopening, mine)`
  // check dropped). One State across A -> B -> A (ProviderScope, no
  // AccountScope: the screen is not rebuilt per generation, as in
  // progress_keeps_its_owner_test). A's first reopen is still out when A's
  // second reopen starts; a landed signal's load (the newest) settles while
  // the second reopen's own load is still out; then the first reopen's load
  // settles. It must not end the second reopen's busy state. B never sees it.
  testWidgets(
      "A -> B -> A: A's first reopen settling does not end A's second "
      "reopen's busy state, and B never sees the busy state", (t) async {
    server.tables['user_profiles'] = [
      {'id': memberA, 'weight_kg': 91.1, 'weight_goal_kg': 81.5},
      {'id': memberB, 'weight_kg': 61.1, 'weight_goal_kg': 55.5},
    ];
    // Every sign is refused throughout: the card shows for A and for B.
    server.refuseSign = true;
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 4000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(home: ProgressScreen(initialTab: 2))));
    await pumpUntil(t, () => notice.evaluate().isNotEmpty, what: "A's card");
    await settleReal(t);
    expect(card(t).busy, isFalse, reason: 'premise');

    final first = await tapReopen(t); // A's first reopen, held
    await switchTo(t, memberB);
    await pumpUntil(t, () => notice.evaluate().isNotEmpty, what: "B's card");
    await settleReal(t);
    expect(server.readsBy(memberB, _progressRead), greaterThan(0),
        reason: 'premise: B was read for B');
    expect(card(t).busy, isFalse,
        reason: "B must never see A's reopen as busy");
    await switchTo(t, memberA);
    await pumpUntil(t, () => notice.evaluate().isNotEmpty, what: "A's card");
    await settleReal(t);
    final asB = server.readsBy(memberB, _progressRead);
    expect(first.answered, isFalse, reason: "premise: A's first still out");
    expect(card(t).busy, isFalse,
        reason: "A's new view: the first reopen was dropped by the switch");

    final second = await tapReopen(t); // A's second reopen, held
    final newest = _next(server, _progressRead);
    sayLanded(LandedData.progress, memberA);
    await pumpUntil(t, () => newest.out, what: 'the newest load');
    await releaseLanded(t, newest);
    expect(card(t).busy, isTrue,
        reason: "premise: the second reopen's own load is still out");
    await releaseLanded(t, first);
    expect(notice, findsOneWidget);
    expect(card(t).busy, isTrue,
        reason: "PK5-M3: A's FIRST reopen ended the busy state of A's "
            'second reopen, whose load is still out');
    await releaseLanded(t, second);
    expect(card(t).busy, isFalse,
        reason: 'the second reopen ends its own busy state');
    expect(server.readsBy(memberB, _progressRead), asB,
        reason: 'nothing more is read as B once A is back');
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 6));
    expect(landedListenerCount, 0);
  });
}
