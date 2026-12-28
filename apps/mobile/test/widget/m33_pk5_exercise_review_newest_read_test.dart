import 'dart:convert';

import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/presentation/exercise_review_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 33 · PK-5 · D9 (S1 survey; M27R QA note 6, the B3b-F8 class): the
// admin exercise review queue.
//
// 1. `_retry` ended busy when ITS read settled, while a newer read (a landed
//    signal's) was still out: the notice's Try again was enabled again while
//    the newest read was still loading.
// 2. `_read` let an OLDER read's failure overwrite `_failedWith` after a
//    newer read had succeeded, and the notice then said that stale failure
//    over the queue.
// Now only the newest read sets or clears `_failedWith`, and Try again stays
// busy until the newest read has settled.
//
// MOCKED: support/landed_screens.dart (real auth, AccountScope). Reads are
// held one at a time (the first queue GET after a mark). An "old" failure is
// a 500 with its own code (OLD01), told apart from the opening refusal
// (XX000). A 500, not a lost connection: postgrest retries a GET whose
// connection failed.
// HOW TO SEE IT FAIL: exercise_review_screen.dart at 4855354 (log
// eng_pk5_before2.*).

const _oldCode = 'OLD01';

/// [LandedServer] that refuses every request [old] accepts with [_oldCode]
/// (decided when it is answered, i.e. once released).
class _Server extends LandedServer {
  bool Function(Sent) old = (_) => false;

  @override
  void reset() {
    super.reset();
    old = (_) => false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final at = log.length;
    final answer = await super.send(request);
    if (log.length > at && old(log[at])) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(
              jsonEncode({'message': 'old refusal', 'code': _oldCode}))),
          500,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    return answer;
  }
}

bool _queue(Sent s) =>
    s.method == 'GET' &&
    s.table == 'custom_exercises' &&
    s.query.contains('submission_status=eq.pending');

/// The first request [match] accepts from now on, and only that one.
bool Function(Sent) _firstFrom(LandedServer server, bool Function(Sent) match) {
  final mark = server.log.length;
  Sent? first;
  return (s) {
    if (first == null && match(s) && server.log.indexOf(s) >= mark) first = s;
    return identical(s, first);
  };
}

void main() {
  final server = _Server();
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
  final notice = find.byType(SectionLoadFailure);
  SectionLoadFailure card(WidgetTester t) =>
      t.widget<SectionLoadFailure>(notice);
  String? codeOf(WidgetTester t) => codeOf2(t, notice);

  /// Opened with the queue refused (XX000): the notice, not busy.
  Future<void> openFailed(WidgetTester t) async {
    server.failing = _queue;
    await mountLanded(t, pages);
    await openPage(t, 'review');
    await pumpUntil(t, () => notice.evaluate().isNotEmpty, what: 'the notice');
    await settleReal(t);
    expect(card(t).busy, isFalse, reason: 'premise: not retrying yet');
    expect(codeOf(t), 'XX000', reason: 'premise: the opening refusal');
    server.failing = (_) => false;
  }

  /// The next queue read, held; refused with OLD01 once released if [old].
  HeldWrite nextRead({bool old = false}) {
    final match = _firstFrom(server, _queue);
    if (old) {
      final before = server.old;
      server.old = (s) => match(s) || before(s);
    }
    return HeldWrite(server, match);
  }

  /// A landed signal starts a newer read; it is held.
  Future<HeldWrite> landed(WidgetTester t, {bool old = false}) async {
    final newer = nextRead(old: old);
    sayLanded(LandedData.exerciseReview, memberA);
    await pumpUntil(t, () => newer.out, what: 'the newer read');
    await t.pump();
    return newer;
  }

  /// Taps Try again; its read is held.
  Future<HeldWrite> tapRetry(WidgetTester t, {bool old = false}) async {
    final retry = nextRead(old: old);
    await t.tap(find.text('Try again'));
    await pumpUntil(t, () => retry.out, what: 'the retry');
    await t.pump();
    expect(card(t).busy, isTrue, reason: 'premise: busy while out');
    return retry;
  }

  testWidgets(
      'THE defect (flag): a landed signal starts a newer read while Try again '
      'is out, and the retry is answered first: Try again stays busy until '
      'the newer read is in', (t) async {
    await openFailed(t);
    final retry = await tapRetry(t);
    final newer = await landed(t);
    await releaseLanded(t, retry);
    expect(notice, findsOneWidget,
        reason: 'premise: the newest read is still out');
    expect(card(t).busy, isTrue,
        reason: 'THE defect (D9): Try again was enabled again while the '
            'newest read was still out');
    final before = server.readsBy(memberA, _queue);
    // Busy, the button is labelled otherwise: tap it by type.
    await t.tap(find.descendant(of: notice, matching: find.byType(TextButton)),
        warnIfMissed: false);
    await settleReal(t);
    expect(server.readsBy(memberA, _queue), before,
        reason: 'a busy Try again reads nothing more');
    await releaseLanded(t, newer);
    expect(notice, findsNothing);
    expect(find.text('Landmine Press'), findsOneWidget,
        reason: 'the queue as read last');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'THE defect (stale failure): an older read fails after a newer one '
      'succeeded; the notice never says that older failure', (t) async {
    await openFailed(t);
    // A landed read goes out (it will be refused, OLD01); the notice stays
    // (not busy) while it is out, and its Try again is tapped.
    final older = await landed(t, old: true);
    expect(card(t).busy, isFalse, reason: 'premise: not retrying');
    final retry = await tapRetry(t); // held to the end: busy throughout
    final newer = await landed(t);
    await releaseLanded(t, newer); // newest at the time: it succeeds
    expect(find.text('Landmine Press'), findsOneWidget,
        reason: 'premise: the newer read is drawn');
    final next = await landed(t);
    await releaseLanded(t, older); // the older read is refused now
    expect(older.answered, isTrue, reason: 'premise: the older read is in');
    // Something draws the screen again while the retry is still busy.
    final last = await landed(t);
    expect(codeOf2(t, notice), isNot(_oldCode),
        reason: 'THE defect (D9): the older read was refused after a newer '
            'read succeeded, and its failure was said');
    await releaseLanded(t, retry);
    await releaseLanded(t, next);
    await releaseLanded(t, last);
    expect(notice, findsNothing);
    expect(find.text('Landmine Press'), findsOneWidget);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'control: the newest read is refused: the notice says ITS failure, not '
      'busy', (t) async {
    await openFailed(t);
    final retry = await tapRetry(t, old: true);
    await releaseLanded(t, retry);
    expect(notice, findsOneWidget);
    expect(card(t).busy, isFalse);
    expect(codeOf(t), _oldCode, reason: 'the newest failure is said');
    await unmountLanded(t);
  });

  testWidgets(
      'control: a retry nothing supersedes ends busy when it is answered',
      (t) async {
    await openFailed(t);
    final retry = await tapRetry(t);
    await releaseLanded(t, retry);
    expect(notice, findsNothing);
    expect(find.text('Landmine Press'), findsOneWidget);
    await unmountLanded(t);
  });

  testWidgets(
      'control: the older read succeeds after the newest was refused: the '
      'notice says the newest failure, not busy', (t) async {
    await openFailed(t);
    final retry = await tapRetry(t); // will succeed
    final newest = await landed(t, old: true);
    await releaseLanded(t, newest);
    await releaseLanded(t, retry);
    expect(notice, findsOneWidget, reason: 'the newest read was refused');
    expect(card(t).busy, isFalse);
    expect(codeOf(t), _oldCode);
    expect(find.text('Landmine Press'), findsNothing);
    await unmountLanded(t);
  });

  // Fix round 1 (lead's mutant PK5-M6: the wait loop replaced by
  // "await out; break;"). The retry's read is superseded TWICE: a second
  // landed signal starts a third read while Try again waits on the second.
  testWidgets(
      'superseded twice: a second landed signal starts a third read while '
      'Try again waits on the second; it stays busy until the third is in',
      (t) async {
    await openFailed(t);
    final retry = await tapRetry(t);
    final second = await landed(t);
    await releaseLanded(t, retry);
    expect(card(t).busy, isTrue,
        reason: 'premise: waiting on the second read (the round-0 defect)');
    final third = await landed(t);
    await releaseLanded(t, second);
    expect(notice, findsOneWidget,
        reason: 'premise: the third read is still out');
    expect(card(t).busy, isTrue,
        reason: 'PK5-M6: Try again ended busy when the read it first waited '
            'on settled, while a newer (third) read was still out');
    final before = server.readsBy(memberA, _queue);
    await t.tap(find.descendant(of: notice, matching: find.byType(TextButton)),
        warnIfMissed: false);
    await settleReal(t);
    expect(server.readsBy(memberA, _queue), before,
        reason: 'a busy Try again reads nothing more');
    await releaseLanded(t, third);
    expect(notice, findsNothing);
    expect(find.text('Landmine Press'), findsOneWidget);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  // Fix round 1 (lead's mutant PK5-M8: an older read's SUCCESS clears
  // `_failedWith`). `_failedWith` is drawn only while the FutureBuilder's
  // snapshot holds no error, a read is out and Try again is busy. The
  // snapshot keeps the last error across a new future (AsyncSnapshot.inState),
  // so the one way to reach it with `_failedWith` set is this: between two
  // frames a landed signal replaces `_future` (no frame: the FutureBuilder is
  // still subscribed to the retry's read) and then the retry's read succeeds;
  // the builder takes that data, and on the next frame it switches to the
  // newest read, waiting, with data and no error. Only the newest read may
  // clear `_failedWith`: the notice stays, busy, with the failure it had —
  // it does not blink to a spinner.
  testWidgets(
      'between two frames a landed read replaces the retry and the retry then '
      'succeeds: the notice stays, busy, saying the failure it had (an older '
      "read's success does not clear it)", (t) async {
    await openFailed(t);
    final retry = await tapRetry(t);
    final newest = nextRead();
    sayLanded(LandedData.exerciseReview, memberA);
    await noFrameUntil(t, () => newest.out, what: 'the newest read, no frame');
    retry.gate.complete();
    await noFrameUntil(t, () => retry.answered, what: 'the retry answered');
    for (var i = 0; i < 8; i++) {
      await noFrameRound(t);
    }
    await t.pump();
    expect(notice, findsOneWidget,
        reason: "PK5-M8: the retry's (older) success cleared the failure, "
            'and the notice blinked to a spinner while the newest read is out');
    expect(card(t).busy, isTrue);
    expect(codeOf(t), 'XX000', reason: 'the failure it had');
    await releaseLanded(t, newest);
    expect(notice, findsNothing);
    expect(find.text('Landmine Press'), findsOneWidget);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });
}

/// Real time for the fake server, then the fake zone's microtasks and
/// zero-length timers; NO frame.
Future<void> noFrameRound(WidgetTester t) async {
  await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
  await t.idle();
}

/// [noFrameRound]s until [condition] holds (30 s of real time at most).
Future<void> noFrameUntil(WidgetTester t, bool Function() condition,
    {required String what}) async {
  final clock = Stopwatch()..start();
  while (!condition()) {
    if (clock.elapsed > const Duration(seconds: 30)) {
      fail('Timed out waiting for $what.');
    }
    await noFrameRound(t);
  }
}

/// The code of the error the notice says, or null when no notice is shown.
String? codeOf2(WidgetTester t, Finder notice) {
  if (notice.evaluate().isEmpty) return null;
  return switch (t.widget<SectionLoadFailure>(notice).error) {
    PostgrestException(:final code) => code,
    _ => null,
  };
}
