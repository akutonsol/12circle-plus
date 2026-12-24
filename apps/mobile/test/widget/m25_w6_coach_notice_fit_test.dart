import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/checkins/presentation/daily_checkin_screen.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/owned_writes_postgrest.dart';
import '../support/owner_harness.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · W6 · M24-X1-COACHNOTICE (results.json _backlog_add #7, from
// I4_X1): the daily check-in's "Your coach will be notified" notice is a Row
// of an icon, a gap and a Text with no Expanded/Flexible. At large text on a
// narrow phone the Text was laid out at its full one-line width and ran out
// of the Row (a RenderFlex overflow, the words clipped). It is now Flexible
// (loose): where it fits it is laid out exactly as before (the 1x control);
// where it did not, it wraps inside the notice. No text changed.
//
// Harness: checkin_form_owner_edges_test's DD-B3 group (the real screen,
// support/owned_writes_postgrest.dart answering one active coach, stress set
// to 4). MOCKED.
// HOW TO SEE IT FAIL: daily_checkin_screen.dart from
// cplus-run/mission25/impl/W6/before/ (logs/COACHNOTICE_before.log).

const _notice = 'Your coach will be notified';

void main() {
  late OwnedWritesPostgrest server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = OwnedWritesPostgrest();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    await signInAs(memberA);
    server.reset();
    server.rows['coach_client_relationships'] = [
      {'coach_id': '00000000-0000-4000-8000-00000000c0a1'},
    ];
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// The notice's Row (the one holding its icon and its words).
  Finder row() =>
      find.ancestor(of: find.text(_notice), matching: find.byType(Row)).first;

  /// The check-in on a [width] dp phone at [scale], stress set to 4.
  Future<void> open(WidgetTester t, double width, double scale) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = Size(width, 6000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [assignedCoachProvider.overrideWith((ref) async => null)],
      child: MaterialApp(
        builder: (c, child) => MediaQuery(
            data:
                MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!),
        home: const DailyCheckinScreen(),
      ),
    ));
    await settleReal(t);
    final stress = find.bySemanticsLabel('Stress Level 4 of 5');
    await t.ensureVisible(stress);
    await t.tap(stress);
    await settleReal(t);
    expect(find.text(_notice), findsOneWidget, reason: 'premise: shown');
  }

  testWidgets(
      'THE defect: 320 dp at 2.0x — the words stay inside the notice '
      '(they ran out of its Row)', (t) async {
    // Other rows of the form may not fit either at 2.0x on 320 dp; this pins
    // the notice's own geometry, and keeps their reports out of the way.
    final previous = FlutterError.onError;
    FlutterError.onError = (_) {};
    try {
      await open(t, 320, 2.0);
      final words = t.getRect(find.text(_notice));
      final box = t.getRect(row());
      expect(words.right, lessThanOrEqualTo(box.right + 0.01),
          reason: 'M24-X1-COACHNOTICE: the words ran past the notice '
              '(${words.right} > ${box.right})');
    } finally {
      FlutterError.onError = previous;
    }
    await closeApp(t);
  });

  testWidgets(
      'control (1x, where it fits): one line, right after the icon and its '
      'gap — as before', (t) async {
    // 500 dp: the test font draws every glyph a full em wide, so the words
    // need more room than a real font's; this is the "it fits" case.
    await open(t, 500, 1.0);
    final words = t.getRect(find.text(_notice));
    final icon = t.getRect(
        find.descendant(of: row(), matching: find.byIcon(Icons.info_outline)));
    expect(words.left, icon.right + 8, reason: 'laid out where it was');
    // Measured on the words' own paragraph (its theme-merged style), not a
    // TextPainter rebuilt here: one line, as wide as the words need.
    final paragraph = t.renderObject<RenderParagraph>(find.text(_notice));
    final lines = paragraph
        .getBoxesForSelection(
            const TextSelection(baseOffset: 0, extentOffset: _notice.length))
        .map((b) => b.top)
        .toSet();
    expect(lines, hasLength(1), reason: 'one line');
    expect(words.width,
        moreOrLessEquals(paragraph.getMaxIntrinsicWidth(double.infinity)),
        reason: 'at its own width');
    await closeApp(t);
  });
}
