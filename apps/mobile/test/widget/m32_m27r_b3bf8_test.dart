import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/presentation/widgets/coach_focus_section.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/landed_progress_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · M27R · B3b-F8 (REVIEW_B3b.md:150-157 and :235-241,
// FINDINGS_DISPOSITION row :77): two busy flags were released when their own
// read was superseded, not when the newest read was in (the REVIEW_B3 F2
// pattern the editor's packs already follow with `packsOut`).
//
// 1. Coach focus `_retry`: the failure card's Try again went back to enabled
//    (not busy) while the newer read a landed signal started was still out.
// 2. Progress `_refresh`: `_refreshing` (a re-entry guard, never drawn) was
//    cleared early, so a second Refresh sent one more read while the newer
//    read was out.
//
// MOCKED: support/landed_screens.dart (real auth, AccountScope);
// support/landed_progress_server.dart for Progress. Reads are held one at a
// time (the first GET of a kind after a mark).
// HOW TO SEE IT FAIL: coach_focus_section.dart and progress_screen.dart at
// c953e46 / 5037ec7 (logs eng_m27r_b3bf8_before.*).

/// Holds the next request [match] accepts, and only that one.
HeldWrite _next(LandedServer server, bool Function(Sent) match) {
  final mark = server.log.length;
  Sent? first;
  return HeldWrite(server, (s) {
    if (first == null && match(s) && server.log.indexOf(s) >= mark) first = s;
    return identical(s, first);
  });
}

bool _coaching(Sent s) =>
    s.method == 'GET' &&
    s.table == 'coach_exercise_media' &&
    !s.query.contains('voice_url');

/// Progress: every read STARTED (its first query).
bool _progressRead(Sent s) =>
    s.method == 'GET' &&
    s.table == 'user_profiles' &&
    s.query.contains('weight_goal_kg');

void main() {
  final reported = <AppFailure>[];
  // One Supabase per file: both groups share the server (Progress needs its
  // photo signing; the coach focus section does not use it).
  final server = ProgressLandedServer();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  group('coach focus _retry', () {
    setUp(() {
      server.reset();
      reported.clear();
      setFailureSink(reported.add);
      server.tables['user_profiles'] = [
        {'id': memberA, 'role': 'coach'},
      ];
      server.tables['coach_exercise_media'] = [
        {
          'coach_id': memberA,
          'exercise_id': 'ex-1',
          'focus': ['A brace'],
          'note': 'A note',
        },
      ];
      server.tables['coach_coaching_packs'] = [];
    });
    tearDown(resetFailureSink);

    final pages = {
      'focus': () => Scaffold(
          appBar: AppBar(title: const Text('Focus')),
          body: const SingleChildScrollView(
              child: CoachFocusSection(exerciseId: 'ex-1'))),
    };

    SectionLoadFailure card(WidgetTester t) =>
        t.widget<SectionLoadFailure>(find.byType(SectionLoadFailure));

    testWidgets(
        'THE defect: a landed signal starts a newer read while Try again is '
        'out, and the retry is answered first: Try again stays busy until the '
        'newer read is in', (t) async {
      server.failing = _coaching;
      await mountLanded(t, pages);
      await openPage(t, 'focus');
      await pumpUntil(t, () => find.byType(SectionLoadFailure).evaluate().isNotEmpty,
          what: 'the failure card');
      // Every read the opening started is in (the role read can start a
      // second one): only the tap's read is held below.
      await settleReal(t);
      expect(card(t).busy, isFalse, reason: 'premise: not retrying yet');
      server.failing = (_) => false;
      final retry = _next(server, _coaching);
      await t.tap(find.text('Try again'));
      await pumpUntil(t, () => retry.out, what: 'the retry');
      await t.pump(); // pumpUntil draws nothing when it is out already
      expect(card(t).busy, isTrue, reason: 'premise: busy while out');
      final newer = _next(server, _coaching);
      sayLanded(LandedData.coachFocus, memberA);
      await pumpUntil(t, () => newer.out, what: 'the newer read');
      await releaseLanded(t, retry);
      expect(find.byType(SectionLoadFailure), findsOneWidget,
          reason: 'premise: the superseded retry is not applied');
      expect(card(t).busy, isTrue,
          reason: 'THE defect (B3b-F8): Try again was enabled again while '
              'the newest read was still out');
      await releaseLanded(t, newer);
      await pumpUntil(t, () => find.text('A brace').evaluate().isNotEmpty,
          what: 'the coaching as read last');
      expect(find.byType(SectionLoadFailure), findsNothing);
      expect(t.takeException(), isNull);
      await unmountLanded(t);
    });

    testWidgets(
        'control: a retry nothing supersedes ends busy when it is answered',
        (t) async {
      server.failing = _coaching;
      await mountLanded(t, pages);
      await openPage(t, 'focus');
      await pumpUntil(t, () => find.byType(SectionLoadFailure).evaluate().isNotEmpty,
          what: 'the failure card');
      // Every read the opening started is in (the role read can start a
      // second one): only the tap's read is held below.
      await settleReal(t);
      final retry = _next(server, _coaching);
      await t.tap(find.text('Try again'));
      await pumpUntil(t, () => retry.out, what: 'the retry');
      await releaseLanded(t, retry);
      expect(card(t).busy, isFalse,
          reason: 'it failed again: the card is back, not busy');
      await unmountLanded(t);
    });
  });

  group('progress _refresh', () {
    setUp(() {
      server.reset();
      reported.clear();
      setFailureSink(reported.add);
      server.tables['user_profiles'] = [
        {'id': memberA, 'weight_kg': 91.1, 'weight_goal_kg': 81.5},
      ];
      server.tables['weight_logs'] = [
        {
          'id': 'w-a',
          'user_id': memberA,
          'weight_kg': 91.7,
          'logged_at': '2026-12-01T08:00:00Z'
        },
      ];
      server.tables['body_measurements'] = [];
      server.tables['progress_photo_logs'] = [];
    });
    tearDown(resetFailureSink);

    final pages = {'progress': () => const ProgressScreen()};
    final refresh = find.text('Refresh');

    /// Loaded once, then two refreshes that fail: two notices with Refresh
    /// (the second queued behind the first).
    Future<void> twoFailedRefreshes(WidgetTester t) async {
      await mountLanded(t, pages);
      await openPage(t, 'progress');
      await pumpUntil(t, () => server.readsBy(memberA, _progressRead) > 0,
          what: 'the first read');
      await settleReal(t);
      server.failing = _progressRead;
      for (var i = 0; i < 2; i++) {
        final n = server.readsBy(memberA, _progressRead);
        sayLanded(LandedData.progress, memberA);
        await pumpUntil(t, () => server.readsBy(memberA, _progressRead) > n,
            what: 'refresh ${i + 1}');
        await settleReal(t);
      }
      server.failing = (_) => false;
      expect(refresh, findsOneWidget, reason: 'premise: the first notice');
    }

    testWidgets(
        "THE defect: a landed signal supersedes Refresh's read and that read "
        'is answered first: a second Refresh sends nothing until the newer '
        'read is in', (t) async {
      await twoFailedRefreshes(t);
      final first = _next(server, _progressRead);
      await t.tap(refresh);
      await pumpUntil(t, () => first.out, what: "the first Refresh's read");
      // The first notice leaves; the queued one shows.
      await t.pump(const Duration(seconds: 1));
      await t.pump(const Duration(seconds: 1));
      expect(refresh, findsOneWidget, reason: 'premise: the second notice');
      final newer = _next(server, _progressRead);
      sayLanded(LandedData.progress, memberA);
      await pumpUntil(t, () => newer.out, what: 'the newer read');
      await releaseLanded(t, first);
      final before = server.readsBy(memberA, _progressRead);
      await t.tap(refresh);
      await settleReal(t);
      expect(server.readsBy(memberA, _progressRead), before,
          reason: 'THE defect (B3b-F8): the guard was released by the '
              'superseded read, and a second Refresh read again');
      await releaseLanded(t, newer);
      expect(t.takeException(), isNull);
      await unmountLanded(t);
    });

    testWidgets(
        'control: once the newer read is in, a Refresh reads again', (t) async {
      await twoFailedRefreshes(t);
      final first = _next(server, _progressRead);
      await t.tap(refresh);
      await pumpUntil(t, () => first.out, what: "the first Refresh's read");
      await t.pump(const Duration(seconds: 1));
      await t.pump(const Duration(seconds: 1));
      expect(refresh, findsOneWidget, reason: 'premise: the second notice');
      final newer = _next(server, _progressRead);
      sayLanded(LandedData.progress, memberA);
      await pumpUntil(t, () => newer.out, what: 'the newer read');
      await releaseLanded(t, first);
      await releaseLanded(t, newer);
      final before = server.readsBy(memberA, _progressRead);
      await t.tap(refresh);
      await settleReal(t);
      expect(server.readsBy(memberA, _progressRead), before + 1);
      await unmountLanded(t);
    });
  });
}
