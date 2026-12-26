import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/presentation/widgets/coach_focus_section.dart';
import 'package:circle_fitness/features/exercise_database/presentation/widgets/coach_voice.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/fake_coach_audio.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · D-02, sweep rows #263 (`_openEditor`: Save coaching, and
// removing the voice note), #264 (`saveAsPack`) and #267
// (`_CoachVoiceRecorderState._stop`, through the editor's `onRecorded`) of
// the coach's focus section.
//
// A coach saves their coaching for an exercise (or records or removes its
// voice note, or saves a cue pack); while it is out the screen that made it
// goes (A -> B -> A, or closed) and a new copy is opened. It read BEFORE the
// write landed and kept the old coaching (or the old packs, in its editor)
// until reopened. Now the writer says it landed: every other open section
// reads its coaching again, and every other open editor its packs.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// the recorder and player at their channels (support/fake_coach_audio.dart).
// HOW TO SEE IT FAIL: lib file from
// cplus-run/mission27/implementations/B3_d02_sites/before/; the REVIEW_B3 F2
// and F3 expectations from
// cplus-run/mission27/implementations/B3b_review_fixes/before/.

typedef _Site = ({
  bool Function(Sent) read,
  bool Function(Sent) writeMatch,
  Future<void> Function(WidgetTester) act,
  bool editorInNewCopy,
  int ownReads,
  int goneReads,
  int refusedReads,
  int refusedNewReads,
  void Function() landed,
  bool Function(WidgetTester) shows,
});

const _idle =
    'Hold to record a voice note, up to 30 seconds. Double-tap to start or stop';
const _stopLabel = 'Recording… Double-tap to stop and send';

/// The section's (and the editor's voice note's) read of the coaching; not
/// the voice note's own look-up before it is removed (`select=voice_url`).
bool _coaching(Sent s) =>
    s.table == 'coach_exercise_media' && !s.query.contains('voice_url');
bool _packs(Sent s) => s.table == 'coach_coaching_packs';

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
      {
        'coach_id': memberB,
        'exercise_id': 'ex-1',
        'focus': ['B hips'],
        'note': 'B note',
        'voice_url': 'voice/b.m4a',
      },
    ];
    server.tables['coach_coaching_packs'] = [
      {
        'id': 'p-a',
        'coach_id': memberA,
        'name': 'A pack',
        'cues': ['A cue']
      },
      {
        'id': 'p-b',
        'coach_id': memberB,
        'name': 'B pack',
        'cues': ['B cue']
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

  Map<String, Object?> rowOfA() => server.tables['coach_exercise_media']!
      .firstWhere((r) => r['coach_id'] == memberA);

  List<String> players(WidgetTester t) => [
        for (final p
            in t.widgetList<CoachVoicePlayer>(find.byType(CoachVoicePlayer)))
          p.url
      ];

  Future<void> openEditor(WidgetTester t) async {
    await t.tap(find.text('Edit').last);
    await pumpUntil(t, () => editor.evaluate().isNotEmpty, what: 'the editor');
    await settleReal(t);
  }

  Future<void> openFocus(WidgetTester t, {bool withEditor = false}) async {
    await openPage(t, 'focus');
    await pumpUntil(t, () => find.text('Edit').evaluate().isNotEmpty,
        what: 'the coaching');
    if (withEditor) await openEditor(t);
  }

  /// Closes the editor over the section (its route); the page stays.
  Future<void> closeEditor(WidgetTester t) async {
    Navigator.of(t.element(editor)).pop();
    await settleReal(t);
    await t.pump(const Duration(seconds: 1));
    expect(editor, findsNothing, reason: 'premise: the editor is gone');
  }

  final sites = <String, _Site>{
    '#263 Save coaching': (
      read: _coaching,
      writeMatch: (s) =>
          s.method == 'POST' && s.table == 'coach_exercise_media',
      act: (t) => t.tap(find.text('Save coaching')),
      editorInNewCopy: false,
      ownReads: 1,
      goneReads: 0,
      refusedReads: 0,
      refusedNewReads: 0,
      landed: () => rowOfA()['focus'] = ['A later'],
      shows: (t) => find.text('A later').evaluate().isNotEmpty,
    ),
    '#263 remove the voice note': (
      read: _coaching,
      writeMatch: (s) =>
          s.method == 'PATCH' && s.table == 'coach_exercise_media',
      act: (t) => t.tap(find.byTooltip('Remove your voice note')),
      editorInNewCopy: false,
      ownReads: 2,
      // M32 · M27R · B3-F7: a gone editor and section read nothing again
      // (they read 2 here, landed or refused, before).
      goneReads: 0,
      refusedReads: 0,
      // REVIEW_B3 F3: said whatever the removal answered, as the screen
      // that made it reads again whatever it answered: the new copy once.
      refusedNewReads: 1,
      landed: () => rowOfA()['voice_url'] = null,
      shows: (t) => !players(t).contains('voice/a.m4a'),
    ),
    '#267 record a voice note': (
      read: _coaching,
      writeMatch: (s) =>
          s.method == 'POST' && s.table == 'coach_exercise_media',
      act: (t) async {
        final h = t.ensureSemantics();
        t.semantics.tap(find.semantics.byLabel(_idle));
        await pumpUntil(t,
            () => find.textContaining('release to send').evaluate().isNotEmpty,
            what: 'recording');
        // Long enough not to be a tap (the recorder reads the real clock).
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 850)));
        t.semantics.tap(find.semantics.byLabel(_stopLabel));
        h.dispose();
      },
      editorInNewCopy: false,
      ownReads: 2,
      goneReads: 0, // M32 · M27R · B3-F7 (was 2)
      refusedReads: 0,
      refusedNewReads: 0,
      landed: () => rowOfA()['voice_url'] = 'voice/a2.m4a',
      shows: (t) => players(t).contains('voice/a2.m4a'),
    ),
    '#264 save these as a pack': (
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
      editorInNewCopy: true,
      ownReads: 1,
      goneReads: 0, // M32 · M27R · B3-F7 (was 1)
      refusedReads: 0,
      refusedNewReads: 0,
      landed: () => server.tables['coach_coaching_packs']!.add({
            'id': 'p-new',
            'coach_id': memberA,
            'name': 'Fresh pack',
            'cues': ['F cue'],
          }),
      shows: (t) => find.text('Fresh pack').evaluate().isNotEmpty,
    ),
  };

  for (final MapEntry(key: name, value: site) in sites.entries) {
    group(name, () {
      /// A's write in the editor of the first copy, held.
      Future<HeldWrite> start(WidgetTester t) async {
        await mountLanded(t, pages);
        await openFocus(t, withEditor: true);
        final held =
            HeldWrite(server, (s) => s.who == memberA && site.writeMatch(s));
        await site.act(t);
        await pumpUntil(t, () => held.out, what: 'the write is out');
        return held;
      }

      Future<void> openNew(WidgetTester t) async {
        await openFocus(t, withEditor: site.editorInNewCopy);
        expect(site.shows(t), isFalse, reason: 'premise: it reads before');
      }

      int reads(String who) => server.readsBy(who, site.read);

      testWidgets(
          'THE defect: A -> B -> A while it is out, a new copy opened: it '
          'lands and the new copy reads again, once', (t) async {
        final w = await start(t);
        await switchAwayAndBack(t);
        await openNew(t);
        final before = reads(memberA);
        final ofB = reads(memberB);
        site.landed();
        await releaseLanded(t, w);
        expect(reads(memberA), before + site.goneReads + 1,
            reason: 'the new copy once (and the gone copy its own '
                '${site.goneReads}, as before)');
        expect(site.shows(t), isTrue);
        expect(reads(memberB), ofB, reason: 'nothing for B');
        await unmountLanded(t);
      });

      testWidgets('closed and reopened while it is out: read again once',
          (t) async {
        final w = await start(t);
        await closeEditor(t);
        await closePage(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openNew(t);
        final before = reads(memberA);
        site.landed();
        await releaseLanded(t, w);
        expect(reads(memberA), before + site.goneReads + 1);
        expect(site.shows(t), isTrue);
        await unmountLanded(t);
      });

      testWidgets(
          "control: A -> B while it is out, B opens it: B's copy reads "
          'nothing more, and nothing is read as A', (t) async {
        final w = await start(t);
        await switchTo(t, memberB);
        await openFocus(t, withEditor: site.editorInNewCopy);
        // REVIEW_B3 F6: the control proves the owner filter only if B's
        // copy listens.
        expect(landedListenerCount, site.editorInNewCopy ? 2 : 1,
            reason: "premise: B's copy listens");
        final ofA = reads(memberA);
        final ofB = reads(memberB);
        await releaseLanded(t, w);
        expect(reads(memberA), ofA);
        expect(reads(memberB), ofB);
        await unmountLanded(t);
      });

      testWidgets(
          'control: no switch, the screen stays: it reads again by itself, '
          'nothing more', (t) async {
        final w = await start(t);
        final before = reads(memberA);
        site.landed();
        await releaseLanded(t, w);
        expect(reads(memberA), before + site.ownReads,
            reason: 'its own re-read; no second one from the signal');
        expect(site.shows(t), isTrue);
        await unmountLanded(t);
      });

      testWidgets(
          'control: a refused write after the screen closed: the new copy '
          'reads again only where the screen re-reads whatever the answer',
          (t) async {
        server.failing = site.writeMatch;
        final w = await start(t);
        await closeEditor(t);
        await closePage(t);
        await openNew(t);
        final before = reads(memberA);
        site.landed();
        await releaseLanded(t, w);
        expect(
            reads(memberA), before + site.refusedReads + site.refusedNewReads,
            reason: 'the new copy reads again ${site.refusedNewReads} '
                'time(s): only where the screen that made it reads again '
                'whatever the answer (the gone copy its own '
                '${site.refusedReads}, as before)');
        // The row was changed on the server (site.landed). Where the new copy
        // reads again (REVIEW_B3 F3: a removal whose answer said "not
        // removed" may still have cleared the row, e.g. a lost answer), it
        // shows the row as it is; elsewhere it keeps what it read.
        expect(site.shows(t), site.refusedNewReads > 0);
        await unmountLanded(t);
      });

      testWidgets(
          'the screen that made it is still mounted under a newer copy: the '
          'newer copy reads again once and shows it', (t) async {
        final w = await start(t);
        await pushAgain(t, 'focus');
        if (site.editorInNewCopy) await openEditor(t);
        expect(landedListenerCount, site.editorInNewCopy ? 4 : 3,
            reason: 'premise: both copies are mounted (section and editor)');
        expect(site.shows(t), isFalse, reason: 'premise');
        final before = reads(memberA);
        site.landed();
        await releaseLanded(t, w);
        expect(reads(memberA), before + site.ownReads + 1,
            reason: 'its own read again, and the newer copy once');
        expect(site.shows(t), isTrue);
        await unmountLanded(t);
      });
    });
  }

  testWidgets(
      "#264: the new editor's own read of the packs is still out when one "
      'lands: the newer read is the one shown', (t) async {
    final site = sites['#264 save these as a pack']!;
    await mountLanded(t, pages);
    await openFocus(t, withEditor: true);
    final w = HeldWrite(server, (s) => s.who == memberA && site.writeMatch(s));
    await site.act(t);
    await pumpUntil(t, () => w.out, what: 'the write is out');
    await closeEditor(t);
    await closePage(t);
    await openFocus(t);
    // The new editor's first read of the packs, held.
    final mark = server.log.length;
    Sent? first;
    final r = HeldWrite(server, (s) {
      if (first == null && _packs(s) && server.log.indexOf(s) >= mark) {
        first = s;
      }
      return identical(s, first);
    });
    await t.tap(find.text('Edit').last);
    await pumpUntil(t, () => r.out, what: "the new editor's read is out");
    site.landed();
    await releaseLanded(t, w);
    expect(editor, findsNothing, reason: 'premise: its first read is held');
    server.tables['coach_coaching_packs']!
        .removeWhere((p) => p['id'] == 'p-new');
    await releaseLanded(t, r);
    await pumpUntil(t, () => editor.evaluate().isNotEmpty, what: 'the editor');
    expect(find.text('Fresh pack'), findsOneWidget,
        reason: 'the read after it landed, not the one before');
    await unmountLanded(t);
  });

  // REVIEW_B3 F2: a caller of the editor's packs read goes on once the
  // NEWEST read is in, not when its own (superseded, so not applied) read
  // is answered first.
  /// Holds the next GET of the packs, and only that one.
  HeldWrite nextPacksRead() {
    final mark = server.log.length;
    Sent? first;
    return HeldWrite(server, (s) {
      if (first == null &&
          s.method == 'GET' &&
          _packs(s) &&
          server.log.indexOf(s) >= mark) {
        first = s;
      }
      return identical(s, first);
    });
  }

  /// Another copy's editor saved [name] (its write landed).
  Future<HeldWrite> packLands(WidgetTester t, String name) async {
    server.tables['coach_coaching_packs']!.add({
      'id': 'p-$name',
      'coach_id': memberA,
      'name': name,
      'cues': ['F cue'],
    });
    final r = nextPacksRead();
    sayLanded(LandedData.coachPacks, memberA);
    await pumpUntil(t, () => r.out, what: 'the read the landed pack started');
    return r;
  }

  testWidgets(
      "REVIEW_B3 F2: a pack lands while the opening editor's first read of "
      'the packs is out, and that read is answered first: the editor opens '
      'once the newer read is in, never with an empty list', (t) async {
    await mountLanded(t, pages);
    await openFocus(t);
    final first = nextPacksRead();
    await t.tap(find.text('Edit').last);
    await pumpUntil(t, () => first.out, what: "the editor's first read");
    final newer = await packLands(t, 'Fresh pack');
    await releaseLanded(t, first);
    expect(editor, findsNothing,
        reason: 'it waits for the newer read (its own is not applied)');
    await releaseLanded(t, newer);
    await pumpUntil(t, () => editor.evaluate().isNotEmpty, what: 'the editor');
    expect(find.text('A pack'), findsOneWidget);
    expect(find.text('Fresh pack'), findsOneWidget);
    await unmountLanded(t);
  });

  testWidgets(
      "REVIEW_B3 F2: a pack lands while the editor's own read after its pack "
      "save is out, and that read is answered first: it says it is saving "
      'until the newer read is in', (t) async {
    await mountLanded(t, pages);
    await openFocus(t, withEditor: true);
    final own = nextPacksRead();
    await t.tap(find.text('＋ Save these as a pack'));
    await settleReal(t);
    await t.enterText(
        find.descendant(
            of: find.byType(AlertDialog), matching: find.byType(TextField)),
        'New pack');
    await t.tap(find.text('Save'));
    await pumpUntil(t, () => own.out, what: 'its own read after the save');
    final newer = await packLands(t, 'Fresh pack');
    await releaseLanded(t, own);
    expect(find.text('Saving pack…'), findsOneWidget,
        reason: 'still saving: the newest read is not in');
    await releaseLanded(t, newer);
    await pumpUntil(t, () => find.text('Fresh pack').evaluate().isNotEmpty,
        what: 'the packs as read last');
    expect(find.text('Saving pack…'), findsNothing);
    await unmountLanded(t);
  });

  testWidgets(
      'REVIEW_B3 F2: a pack lands while the retry of a failed packs read is '
      'out, and the retry is answered first: it stays busy until the newer '
      'read is in', (t) async {
    server.failing = (s) => s.method == 'GET' && _packs(s);
    await mountLanded(t, pages);
    await openFocus(t, withEditor: true);
    expect(find.text("Couldn't load your cue packs"), findsOneWidget,
        reason: 'premise: the first read failed');
    server.failing = (_) => false;
    final retry = nextPacksRead();
    await t.tap(find.text('Try again'));
    await pumpUntil(t, () => retry.out, what: 'the retry');
    final newer = await packLands(t, 'Fresh pack');
    await releaseLanded(t, retry);
    expect(t.widget<SectionLoadFailure>(find.byType(SectionLoadFailure)).busy,
        isTrue,
        reason: 'still retrying: the newest read is not in');
    await releaseLanded(t, newer);
    await pumpUntil(t, () => find.text('Fresh pack').evaluate().isNotEmpty,
        what: 'the packs');
    expect(find.text("Couldn't load your cue packs"), findsNothing);
    await unmountLanded(t);
  });

  testWidgets(
      'one listener per open section and one per open editor, none after '
      'they close', (t) async {
    await mountLanded(t, pages);
    expect(landedListenerCount, 0);
    await openFocus(t);
    expect(landedListenerCount, 1);
    await openEditor(t);
    expect(landedListenerCount, 2);
    await closeEditor(t);
    expect(landedListenerCount, 1);
    await closePage(t);
    expect(landedListenerCount, 0);
    await unmountLanded(t);
  });
}
