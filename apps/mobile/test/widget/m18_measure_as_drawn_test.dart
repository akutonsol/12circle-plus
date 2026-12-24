import 'dart:io';

import 'package:circle_fitness/core/widgets/line_width.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/messaging/domain/messaging_provider.dart';
import 'package:circle_fitness/features/messaging/presentation/messaging_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';
import '../support/owned_rows_postgrest.dart';
import '../support/settled.dart';
import '../support/two_member_postgrest.dart';

// Mission 18 · R2-F5 (M17 review 2, finding 5): measure text as it is drawn.
//
// Three screens decide from a text's width whether it stays beside its
// neighbour or goes under it: the inbox's time (messaging_screen.dart,
// UX-18), a meal card's kcal / protein (nutrition_screen.dart, UX-17) and the
// Log Measurements sheet's labels and figures (progress_screen.dart). Each
// measured with its own TextPainter over the bare style, while the Text it
// measures draws in that style MERGED over the inherited DefaultTextStyle
// (the app's theme: GoogleFonts Inter, its letter spacing). So the decision
// was taken on a width the member never sees: with a theme that draws wider
// than the bare style, a time that takes more than 35% of the row stayed
// beside the name.
//
// They now measure with the core lineWidth (lib/core/widgets/line_width.dart),
// which merges the DefaultTextStyle as Text does.
//
// LIMIT: the test font draws every family alike, so the real difference
// (Inter against the platform default) cannot be shown here. An inherited
// letter spacing stands in for "the theme draws it wider". It is not a
// real-device or real-font check.
//
// HOW TO SEE IT FAIL: the three screens from
// cplus-run/mission18/before_copies/r2f5/ (failfirst/m18_r2f5_prefix.log).

const _conv = 'conv-m18-r2f5';

void main() {
  final server = OwnedRowsPostgrest();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
  });

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 7));
    await t.runAsync(() => settled(server));
    await t.pump(const Duration(minutes: 2));
  }

  Future<void> openInbox(WidgetTester t, {double? letterSpacing}) async {
    final c = ProviderContainer(overrides: [
      currentUserProfileProvider
          .overrideWith((ref) async => {'id': memberA, 'role': 'client'}),
      conversationsProvider.overrideWith((ref) async => [
            {
              'id': _conv,
              'participant': {
                'id': 'coach-m18-r2f5',
                'first_name': 'Sam',
                'last_name': 'Lee',
                'role': 'coach',
              },
              'last_message': 'See you Thursday.',
              'last_message_at': DateTime.now()
                  .toUtc()
                  .subtract(const Duration(hours: 3))
                  .toIso8601String(),
            },
          ]),
    ]);
    addTearDown(c.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
            theme: letterSpacing == null
                ? null
                : ThemeData(
                    textTheme: TextTheme(
                        bodyMedium: TextStyle(letterSpacing: letterSpacing))),
            home: const MessagingScreen())));
    await settledFrames(t, server, step: const Duration(milliseconds: 50));
  }

  testWidgets('core lineWidth measures in the inherited style, as Text draws',
      (t) async {
    late double bare, measured;
    late Size drawn;
    await t.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: DefaultTextStyle(
        style: const TextStyle(letterSpacing: 10),
        child: Builder(builder: (context) {
          const style = TextStyle(fontSize: 11);
          measured = lineWidth(context, '3h ago', style);
          final p = TextPainter(
              text: const TextSpan(text: '3h ago', style: style),
              textDirection: TextDirection.ltr)
            ..layout();
          bare = p.width;
          p.dispose();
          return const Center(
              child: Text('3h ago', style: TextStyle(fontSize: 11)));
        }),
      ),
    ));
    drawn = t.getSize(find.text('3h ago'));
    expect(measured, closeTo(drawn.width, 0.5),
        reason: 'lineWidth gives the width Text draws');
    expect(bare, lessThan(drawn.width - 1),
        reason: 'premise: the bare style alone measures narrower');
  });

  testWidgets(
      'the inbox time goes under the name when, AS DRAWN, it takes more '
      'than 35% of the row', (t) async {
    fitWindow(t, 390, 844, 1.0);
    await openInbox(t, letterSpacing: 12);
    final time = find.text('3h ago');
    expect(time, findsOneWidget, reason: 'premise: the conversation is listed');
    expect(DefaultTextStyle.of(t.element(time)).style.letterSpacing, 12,
        reason: 'premise: the theme reaches the row');

    // The row the decision is taken in: the column beside the avatar
    // (an Expanded, so its width is the LayoutBuilder's maxWidth).
    final row = t
        .getSize(find
            .ancestor(
                of: find.byType(LayoutBuilder), matching: find.byType(Column))
            .first)
        .width;
    final drawn = t.getSize(time).width;
    expect(drawn, greaterThan(row * 0.35),
        reason: 'premise: as drawn, the time takes more than 35% of the row '
            '($drawn of $row)');

    final name = t.getRect(find.text('Sam Lee'));
    expect(t.getRect(time).top, greaterThanOrEqualTo(name.bottom - 0.5),
        reason: 'THE defect: the decision used the bare style\'s width, so '
            'the time stayed beside the name');
    await close(t);
  });

  testWidgets('control: in the plain theme, at 1x on 390 dp, beside the name',
      (t) async {
    fitWindow(t, 390, 844, 1.0);
    await openInbox(t);
    final name = t.getRect(find.text('Sam Lee'));
    final time = t.getRect(find.text('3h ago'));
    expect(time.top, lessThan(name.bottom), reason: 'on the same row');
    expect(time.left, greaterThanOrEqualTo(name.right - 0.5));
    await close(t);
  });

  // Nutrition's meal card and Progress's Log Measurements sheet have no
  // harness light enough to repeat here (each has its own fake server in its
  // M17 fit test, which still runs). This guard keeps all three screens on
  // the shared measurer.
  test('the three screens measure with the core lineWidth, not a copy', () {
    const files = {
      'lib/features/messaging/presentation/messaging_screen.dart': 1,
      'lib/features/nutrition/presentation/nutrition_screen.dart': 2,
      'lib/features/progress/presentation/progress_screen.dart': 4,
    };
    for (final MapEntry(key: path, value: calls) in files.entries) {
      final src = File(path).readAsStringSync();
      expect(src, contains("import '../../../core/widgets/line_width.dart';"),
          reason: '$path: imports the core measurer');
      expect(
          RegExp(r'(?<![\w.])lineWidth\(context|(?<![\w.])lineWidth\(boxCtx')
              .allMatches(src)
              .length,
          calls,
          reason: '$path: every width decision measures with lineWidth');
      expect(src, isNot(contains('_sheetLineWidth')), reason: path);
      expect(src, isNot(contains('double _lineWidth(')), reason: path);
    }
    // Messaging draws no text itself: no TextPainter at all.
    expect(
        File('lib/features/messaging/presentation/messaging_screen.dart')
            .readAsStringSync(),
        isNot(contains('TextPainter(')));
  });
}
