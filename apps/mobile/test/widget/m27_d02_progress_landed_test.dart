import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/fake_image_picker.dart';
import '../support/landed_progress_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · D-02, sweep rows #362 (`_pickAndUploadPhoto`), #363
// (`_setBaselinePhoto`), #364 (`LogMeasurementSheetState._save`), #366
// (`_supabaseProgressInsert`, the sheets' insert) and #367
// (`LogWeightSheetState._save`) of the Progress screen.
//
// A member saves a weigh-in, a measurement or a photo; while it is out the
// screen (or its sheet) that made it goes (A -> B -> A, or closed) and a new
// copy of Progress is opened. It read BEFORE the write landed and kept the
// old figures until reopened: the screen reads again only by itself, behind
// `if (!mounted)` (in `_loadData`, or the sheet's `if (mounted && …)` before
// `onSaved`). Now the writer says the write landed and every other open copy
// reads again. A sheet passes its screen as `from` only when it will itself
// make that screen read (it is still open).
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// support/landed_progress_server.dart (photo signing); the image picker at
// its channel. The progress read is counted by its first query, the
// user_profiles GET of weight_goal_kg (one per read started).
// HOW TO SEE IT FAIL: lib file from
// cplus-run/mission27/implementations/B3_d02_sites/before/.

typedef _Site = ({
  int tab,
  bool sheet,
  Future<HeldWrite> Function(WidgetTester) write,
  bool Function(Sent) writeMatch,
  void Function() landed,
  void Function(WidgetTester) before,
  void Function(WidgetTester) after,
});

const _at = '2026-12-01T08:00:00Z';
const _later = '2026-12-02T08:00:00Z';

/// Every read of the screen's figures STARTED (its first query): a read a
/// newer one drops before its weight query is still counted.
bool _reads(Sent s) =>
    s.table == 'user_profiles' && s.query.contains('weight_goal_kg');

void main() {
  final server = ProgressLandedServer();
  final picker = FakeImagePicker();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
    picker.install();
  });
  tearDownAll(picker.dispose);

  setUp(() {
    server.reset();
    picker.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      {'id': memberA, 'weight_kg': 91.1, 'weight_goal_kg': 81.5},
      {'id': memberB, 'weight_kg': 61.1, 'weight_goal_kg': 55.5},
    ];
    server.tables['weight_logs'] = [
      {'id': 'w-a', 'user_id': memberA, 'weight_kg': 91.7, 'logged_at': _at},
      {'id': 'w-b', 'user_id': memberB, 'weight_kg': 62.3, 'logged_at': _at},
    ];
    server.tables['body_measurements'] = [
      {'id': 'm-a', 'user_id': memberA, 'waist_cm': 99.9, 'logged_at': _at},
      {'id': 'm-b', 'user_id': memberB, 'waist_cm': 66.6, 'logged_at': _at},
    ];
    server.tables['progress_photo_logs'] = [];
  });
  tearDown(resetFailureSink);

  /// URLs of every photo on screen.
  Iterable<String> photos(WidgetTester t) => t
      .widgetList<Image>(find.byType(Image))
      .map((i) => i.image)
      .whereType<NetworkImage>()
      .map((i) => i.url);

  Future<void> tapThrough(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pump();
    await t.tap(f);
    await settleReal(t);
  }

  Future<HeldWrite> sheetSave(
      WidgetTester t, String table, Finder opener, String save) async {
    // Tapped where it is: `ensureVisible` on the weight tab's "+" scrolled
    // the tabs sideways, to Measurements.
    await t.tap(opener);
    await settleReal(t);
    expect(find.text(save), findsOneWidget, reason: 'premise: the sheet');
    final w = holdA(server, 'POST', table);
    await t.tap(find.text(save));
    await pumpUntil(t, () => w.out, what: 'the save is out');
    return w;
  }

  Future<HeldWrite> pickAndHold(
      WidgetTester t, Finder opener, bool Function(Sent) match) async {
    final w = HeldWrite(server, (s) => s.who == memberA && match(s));
    await tapThrough(t, opener);
    await tapThrough(t, find.text('Choose from Gallery'));
    await pumpUntil(t, () => w.out, what: 'the photo write is out');
    return w;
  }

  /// Back one page: the Progress on top goes (it has no back button of its
  /// own); [toBase]: and BASE is what is left.
  Future<void> popProgress(WidgetTester t, {bool toBase = true}) async {
    Navigator.of(t.element(find.byType(ProgressScreen).last)).pop();
    await settleReal(t);
    await t.pump(const Duration(seconds: 1));
    if (toBase) {
      expect(find.text('BASE'), findsOneWidget, reason: 'premise: closed');
    }
  }

  bool galleryLog(Sent s) =>
      s.method == 'POST' && s.table == 'progress_photo_logs';
  bool frontUpload(Sent s) =>
      s.method == 'POST' &&
      s.path.contains('/object/progress-photos/$memberA/front.');

  final sites = <String, _Site>{
    '#367 log a weigh-in (sheet; #366 its insert)': (
      tab: 0,
      sheet: true,
      write: (t) => sheetSave(
          t,
          'weight_logs',
          find.descendant(
              of: find.byWidgetPredicate(
                  (w) => w is Semantics && w.properties.label == 'Log Weight'),
              matching: find.byIcon(Icons.add)),
          'Save Entry'),
      writeMatch: (s) => s.method == 'POST' && s.table == 'weight_logs',
      landed: () => server.tables['weight_logs']!.insert(0, {
            'id': 'w-new',
            'user_id': memberA,
            'weight_kg': 88.2,
            'logged_at': _later,
          }),
      before: (t) => expect(find.text('88.2'), findsNothing),
      after: (t) => expect(find.text('88.2'), findsWidgets),
    ),
    '#364 log measurements (sheet; #366 its insert)': (
      tab: 1,
      sheet: true,
      write: (t) => sheetSave(t, 'body_measurements',
          find.text('Log Measurement'), 'Save Measurements'),
      writeMatch: (s) => s.method == 'POST' && s.table == 'body_measurements',
      landed: () => server.tables['body_measurements']!.insert(0, {
            'id': 'm-new',
            'user_id': memberA,
            'waist_cm': 77.7,
            'logged_at': _later,
          }),
      before: (t) => expect(find.textContaining('77.7'), findsNothing),
      after: (t) => expect(find.textContaining('77.7'), findsWidgets),
    ),
    '#362 add a gallery photo': (
      tab: 2,
      sheet: false,
      write: (t) => pickAndHold(t, find.text('Add Photo'), galleryLog),
      writeMatch: galleryLog,
      landed: () {
        const path = '$memberA/gallery_landed.png';
        server.objects.add(path);
        server.tables['progress_photo_logs']!.insert(0, {
          'id': 'p-new',
          'user_id': memberA,
          'storage_path': path,
          'side': 'gallery',
          'logged_at': _later,
        });
      },
      before: (t) =>
          expect(photos(t).where((u) => u.contains('gallery_landed')), isEmpty),
      after: (t) => expect(
          photos(t).where((u) => u.contains('gallery_landed')), isNotEmpty),
    ),
    '#363 set the front baseline photo': (
      tab: 2,
      sheet: false,
      write: (t) => pickAndHold(t, find.text('Front').first, frontUpload),
      writeMatch: frontUpload,
      landed: () => server.objects.add('$memberA/front.png'),
      before: (t) =>
          expect(photos(t).where((u) => u.contains('/front.')), isEmpty),
      after: (t) =>
          expect(photos(t).where((u) => u.contains('/front.')), isNotEmpty),
    ),
  };

  for (final MapEntry(key: name, value: site) in sites.entries) {
    group(name, () {
      final pages = {'progress': () => ProgressScreen(initialTab: site.tab)};

      Future<void> openProgress(WidgetTester t) async {
        await openPage(t, 'progress');
        await pumpUntil(
            t,
            () =>
                server.readsBy(memberA, _reads) > 0 ||
                server.readsBy(memberB, _reads) > 0,
            what: 'a progress read');
        await settleReal(t);
        site.before(t);
      }

      Future<HeldWrite> start(WidgetTester t) async {
        await mountLanded(t, pages);
        await openProgress(t);
        return site.write(t);
      }

      /// Closes the sheet the write was made in (its route), the page stays.
      Future<void> closeSheet(WidgetTester t) async {
        final sheet = find.byWidgetPredicate(
            (w) => w is LogWeightSheet || w is LogMeasurementSheet);
        Navigator.of(t.element(sheet)).pop();
        await settleReal(t);
        await t.pump(const Duration(seconds: 1));
        expect(sheet, findsNothing, reason: 'premise: the sheet is gone');
      }

      testWidgets(
          'THE defect: A -> B -> A while the write is out, a new copy '
          'opened: it lands and the new copy reads again, once', (t) async {
        final w = await start(t);
        await switchAwayAndBack(t);
        await openProgress(t);
        final before = server.readsBy(memberA, _reads);
        final ofB = server.readsBy(memberB, _reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + 1);
        site.after(t);
        expect(server.readsBy(memberB, _reads), ofB, reason: 'nothing for B');
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });

      testWidgets('closed and reopened while it is out: read again once',
          (t) async {
        final w = await start(t);
        if (site.sheet) await closeSheet(t);
        await popProgress(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openProgress(t);
        final before = server.readsBy(memberA, _reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + 1);
        site.after(t);
        expect(t.takeException(), isNull);
        await unmountLanded(t);
      });

      testWidgets(
          "control: A -> B while it is out, B opens Progress: B's copy reads "
          'nothing more, and nothing is read as A', (t) async {
        final w = await start(t);
        await switchTo(t, memberB);
        await openProgress(t);
        expect(landedListenerCount, 1, reason: "premise: B's copy listens");
        final ofA = server.readsBy(memberA, _reads);
        final ofB = server.readsBy(memberB, _reads);
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), ofA);
        expect(server.readsBy(memberB, _reads), ofB);
        await unmountLanded(t);
      });

      testWidgets(
          'control: no switch, the screen stays: read again once, by itself',
          (t) async {
        final w = await start(t);
        final before = server.readsBy(memberA, _reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + 1,
            reason: 'its own re-read; no second one from the signal');
        site.after(t);
        await unmountLanded(t);
      });

      testWidgets(
          'control: a refused write after the screen closed reads nothing',
          (t) async {
        server.failing = site.writeMatch;
        final w = await start(t);
        if (site.sheet) await closeSheet(t);
        await popProgress(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openProgress(t);
        final before = server.readsBy(memberA, _reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before,
            reason: 'nothing was saved, so nothing to read again');
        site.before(t);
        await unmountLanded(t);
      });

      if (!site.sheet) {
        testWidgets(
            'the screen that made it is still mounted under a newer copy: '
            'the newer copy reads again once and shows it', (t) async {
          final w = await start(t);
          await pushAgain(t, 'progress');
          expect(landedListenerCount, 2,
              reason: 'premise: both copies are mounted');
          site.before(t);
          final before = server.readsBy(memberA, _reads);
          site.landed();
          await releaseLanded(t, w);
          expect(server.readsBy(memberA, _reads), before + 2,
              reason: 'the sender reads again itself, and the newer copy once');
          site.after(t);
          await unmountLanded(t);
        });
      } else {
        // The sheet is the sender: it pops the route on top when it saves
        // (`Navigator.pop`), so it is not left under a newer copy here. An
        // OLDER copy under the page that opened it shows the same contract:
        // the sheet is still mounted when it says it.
        testWidgets(
            'an older copy is mounted under the page whose sheet made it: '
            'that page reads by itself, the older copy once', (t) async {
          await mountLanded(t, pages);
          await openProgress(t);
          await pushAgain(t, 'progress');
          expect(landedListenerCount, 2,
              reason: 'premise: both copies are mounted');
          final w = await site.write(t);
          final before = server.readsBy(memberA, _reads);
          site.landed();
          await releaseLanded(t, w);
          expect(server.readsBy(memberA, _reads), before + 2,
              reason: 'the page through onSaved, the older copy once');
          site.after(t);
          await popProgress(t, toBase: false);
          expect(landedListenerCount, 1, reason: 'premise: the older copy');
          site.after(t);
          await unmountLanded(t);
        });
      }

      if (site.sheet) {
        testWidgets(
            'the sheet closed while its write is out, the page stays: the '
            'page reads again once', (t) async {
          final w = await start(t);
          await closeSheet(t);
          expect(landedListenerCount, 1, reason: 'premise: the page is open');
          final before = server.readsBy(memberA, _reads);
          site.landed();
          await releaseLanded(t, w);
          expect(server.readsBy(memberA, _reads), before + 1);
          site.after(t);
          await unmountLanded(t);
        });
      }
    });
  }

  testWidgets('one listener per open Progress, none after it closes',
      (t) async {
    await mountLanded(t, {'progress': () => const ProgressScreen()});
    expect(landedListenerCount, 0);
    await openPage(t, 'progress');
    expect(landedListenerCount, 1);
    await popProgress(t);
    expect(landedListenerCount, 0);
    await unmountLanded(t);
  });
}
