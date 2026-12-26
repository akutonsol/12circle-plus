import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/presentation/widgets/coach_focus_section.dart';
import 'package:circle_fitness/features/exercise_database/presentation/widgets/coach_voice.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/fake_coach_audio.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · M27R · B3-F7 (REVIEW_B3.md:177 and :306-315,
// FINDINGS_DISPOSITION row :73): the coach focus section and its editor
// read again after they were gone, and the editor's own sign-in counter
// leaked.
//
// 1. Removing the voice note, recording one, or saving a cue pack, then
//    closing the editor and the page while the write is out: when it landed
//    the gone editor read the coaching (`rereadSheet`) or the packs
//    (`loadPacks`) again, and the gone section read its coaching again
//    (`_load` -> `_loadFor`, which sent BEFORE its `mounted` check). Nothing
//    of it could be drawn. Now the sheet reads only while it is mounted
//    (`ctx.mounted`), and the section only while it is (`mounted`, before
//    anything is sent). Other copies are still told (sayLanded), and a
//    section still open under a closed sheet still reads its own coaching.
// 2. The editor's `_SignIns` (an auth subscription) was cancelled only in the
//    sheet's `whenComplete`. When the tree is torn down with the sheet open,
//    that never runs: the subscription stayed. Now the section tracks it as
//    it tracks the editor's pack listener, and cancels it when it goes.
//    Observed through the auth stream itself: an auth error reaches every
//    live `_SignIns`, which records it under 'CoachFocusSection._SignIns'.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// the recorder and player at their channels (support/fake_coach_audio.dart).
// HOW TO SEE IT FAIL: coach_focus_section.dart at c953e46 / 5037ec7
// (logs eng_m27r_b3f7_before.*).

typedef _Site = ({
  bool Function(Sent) read,
  bool Function(Sent) writeMatch,
  Future<void> Function(WidgetTester) act,
  int sheetOpenReads,
  int sheetClosedReads,
});

const _idle =
    'Hold to record a voice note, up to 30 seconds. Double-tap to start or stop';
const _stopLabel = 'Recording… Double-tap to stop and send';

bool _coaching(Sent s) =>
    s.method == 'GET' &&
    s.table == 'coach_exercise_media' &&
    !s.query.contains('voice_url');
bool _packs(Sent s) => s.method == 'GET' && s.table == 'coach_coaching_packs';

void main() {
  final server = LandedServer();
  final audio = FakeCoachAudio();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    audio.install();
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'coach'},
    ];
    server.tables['coach_exercise_media'] = [
      {
        'coach_id': memberA,
        'exercise_id': 'ex-1',
        'focus': ['A brace'],
        'note': 'A note',
        'voice_url': 'voice/a.m4a',
      },
    ];
    server.tables['coach_coaching_packs'] = [
      {
        'id': 'p-a',
        'coach_id': memberA,
        'name': 'A pack',
        'cues': ['A cue']
      },
    ];
  });
  tearDown(() {
    resetFailureSink();
    audio.uninstall();
  });

  final pages = {
    'focus': () => Scaffold(
        appBar: AppBar(title: const Text('Focus')),
        body: const SingleChildScrollView(
            child: CoachFocusSection(exerciseId: 'ex-1'))),
  };
  final editor = find.text('Coach this exercise');

  Future<void> openFocus(WidgetTester t) async {
    await openPage(t, 'focus');
    await pumpUntil(t, () => find.text('Edit').evaluate().isNotEmpty,
        what: 'the coaching');
    await t.tap(find.text('Edit').last);
    await pumpUntil(t, () => editor.evaluate().isNotEmpty, what: 'the editor');
    await settleReal(t);
  }

  Future<void> closeEditor(WidgetTester t) async {
    Navigator.of(t.element(editor)).pop();
    await settleReal(t);
    await t.pump(const Duration(seconds: 1));
    expect(editor, findsNothing, reason: 'premise: the editor is gone');
  }

  final sites = <String, _Site>{
    'remove the voice note': (
      read: _coaching,
      writeMatch: (s) =>
          s.method == 'PATCH' && s.table == 'coach_exercise_media',
      act: (t) => t.tap(find.byTooltip('Remove your voice note')),
      // The sheet's own read, and the section's.
      sheetOpenReads: 2,
      // The section's only.
      sheetClosedReads: 1,
    ),
    'record a voice note': (
      read: _coaching,
      writeMatch: (s) =>
          s.method == 'POST' && s.table == 'coach_exercise_media',
      act: (t) async {
        final h = t.ensureSemantics();
        t.semantics.tap(find.semantics.byLabel(_idle));
        await pumpUntil(t,
            () => find.textContaining('release to send').evaluate().isNotEmpty,
            what: 'recording');
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 850)));
        t.semantics.tap(find.semantics.byLabel(_stopLabel));
        h.dispose();
      },
      sheetOpenReads: 2,
      sheetClosedReads: 1,
    ),
    'save these as a pack': (
      read: _packs,
      writeMatch: (s) =>
          s.method == 'POST' && s.table == 'coach_coaching_packs',
      act: (t) async {
        await t.tap(find.text('＋ Save these as a pack'));
        await settleReal(t);
        await t.enterText(
            find.descendant(
                of: find.byType(AlertDialog), matching: find.byType(TextField)),
            'New pack');
        await t.tap(find.text('Save'));
      },
      sheetOpenReads: 1,
      // Only the sheet reads its packs.
      sheetClosedReads: 0,
    ),
  };

  for (final MapEntry(key: name, value: site) in sites.entries) {
    group(name, () {
      Future<HeldWrite> start(WidgetTester t) async {
        await mountLanded(t, pages);
        await openFocus(t);
        final held =
            HeldWrite(server, (s) => s.who == memberA && site.writeMatch(s));
        await site.act(t);
        await pumpUntil(t, () => held.out, what: 'the write is out');
        return held;
      }

      int reads() => server.readsBy(memberA, site.read);

      testWidgets(
          'THE defect: the editor and the page closed while it is out: when '
          'it lands nothing gone reads again', (t) async {
        final w = await start(t);
        await closeEditor(t);
        await closePage(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the section and the editor are gone');
        final before = reads();
        await releaseLanded(t, w);
        expect(reads(), before,
            reason: 'THE defect (B3-F7): the gone editor/section read again');
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });

      testWidgets(
          'THE defect: A -> B -> A while it is out (the section and editor '
          'went with the generation): when it lands nothing gone reads again',
          (t) async {
        final w = await start(t);
        await switchAwayAndBack(t);
        final before = reads();
        await releaseLanded(t, w);
        expect(reads(), before,
            reason: 'THE defect (B3-F7): the gone editor/section read again '
                "as A (A is signed in again: mine() holds)");
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });

      testWidgets(
          'THE defect (sheet only): the editor closed, the section stays: '
          'only the section reads its own (${site.sheetClosedReads}), the '
          'gone sheet nothing', (t) async {
        final w = await start(t);
        await closeEditor(t);
        expect(landedListenerCount, 1, reason: 'premise: the section is open');
        final before = reads();
        await releaseLanded(t, w);
        expect(reads(), before + site.sheetClosedReads);
        await unmountLanded(t);
      });

      testWidgets(
          'control: nothing closed: the sheet and the section read as before '
          '(${site.sheetOpenReads})', (t) async {
        final w = await start(t);
        final before = reads();
        await releaseLanded(t, w);
        expect(reads(), before + site.sheetOpenReads);
        await unmountLanded(t);
      });
    });
  }

  testWidgets(
      'THE defect: a refused removal after the editor and the page closed: '
      'nothing gone reads again', (t) async {
    final site = sites['remove the voice note']!;
    server.failing = site.writeMatch;
    await mountLanded(t, pages);
    await openFocus(t);
    final w = HeldWrite(server, (s) => s.who == memberA && site.writeMatch(s));
    await site.act(t);
    await pumpUntil(t, () => w.out, what: 'the removal is out');
    await closeEditor(t);
    await closePage(t);
    final before = server.readsBy(memberA, _coaching);
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _coaching), before);
    expect(
        reported.any((f) => f.origin.startsWith('CustomExerciseService.')),
        isTrue,
        reason: 'premise: the removal was refused');
    await unmountLanded(t);
  });

  testWidgets(
      "other copies are still told when the gone editor's write lands: a "
      'new copy opened reads again once, and the gone one nothing',
      (t) async {
    final site = sites['remove the voice note']!;
    await mountLanded(t, pages);
    await openFocus(t);
    final w = HeldWrite(server, (s) => s.who == memberA && site.writeMatch(s));
    await site.act(t);
    await pumpUntil(t, () => w.out, what: 'the removal is out');
    await closeEditor(t);
    await closePage(t);
    await openPage(t, 'focus');
    await pumpUntil(t, () => find.text('Edit').evaluate().isNotEmpty,
        what: 'the new copy');
    final before = server.readsBy(memberA, _coaching);
    server.tables['coach_exercise_media']!.first['voice_url'] = null;
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _coaching), before + 1,
        reason: 'the new copy once; nothing from the gone one');
    expect(
        t
            .widgetList<CoachVoicePlayer>(find.byType(CoachVoicePlayer))
            .map((p) => p.url),
        isNot(contains('voice/a.m4a')));
    await unmountLanded(t);
  });

  // ── the editor's _SignIns ───────────────────────────────────────────────
  int signInsHeard() =>
      reported.where((f) => f.origin == 'CoachFocusSection._SignIns').length;

  Future<void> authError(WidgetTester t) async {
    // The only way to reach every live auth subscription from a test: there
    // is no public listener count. gotrue marks it internal (supabase_flutter
    // uses it); a test probe only, never lib code.
    // ignore: invalid_use_of_internal_member
    Supabase.instance.client.auth.notifyException(StateError('probe'));
    await settleNoFrame(t, rounds: 4);
  }

  testWidgets(
      "THE defect: the tree torn down with the editor open: the editor's "
      'sign-in counter stops listening to auth', (t) async {
    // Counters an earlier test in this isolate leaked (the defect itself,
    // before the fix) hear it too: everything is measured from here.
    await authError(t);
    final leakedBefore = signInsHeard();
    reported.clear();
    await mountLanded(t, pages);
    await openPage(t, 'focus');
    await pumpUntil(t, () => find.text('Edit').evaluate().isNotEmpty,
        what: 'the coaching');
    await authError(t);
    final sectionOnly = signInsHeard();
    reported.clear();
    await t.tap(find.text('Edit').last);
    await pumpUntil(t, () => editor.evaluate().isNotEmpty, what: 'the editor');
    await settleReal(t);
    await authError(t);
    expect(signInsHeard(), sectionOnly + 1,
        reason: "premise: the open editor's counter listens too");
    reported.clear();
    await unmountAll(t);
    expect(landedListenerCount, 0, reason: 'premise: everything is gone');
    await authError(t);
    expect(signInsHeard(), leakedBefore,
        reason: "THE defect (B3-F7): the editor's _SignIns leaked: its auth "
            'subscription outlived the torn-down sheet');
  });

  testWidgets(
      'control: the editor closed normally, then the page: nothing listens '
      '(whenComplete still disposes it)', (t) async {
    await authError(t);
    final leakedBefore = signInsHeard();
    reported.clear();
    await mountLanded(t, pages);
    await openFocus(t);
    await closeEditor(t);
    await authError(t);
    expect(signInsHeard(), greaterThan(leakedBefore),
        reason: "premise: the open section's counter listens");
    reported.clear();
    await closePage(t);
    await authError(t);
    expect(signInsHeard(), leakedBefore);
    await unmountLanded(t);
  });
}
