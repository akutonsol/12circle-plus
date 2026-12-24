import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// Mission 24 · Item 3 · M23-R2-3 (test only): Body Progress asks for its
// Day-1 photos in ONE batch sign request (M23 E-19). When that whole request
// fails, every side is "Couldn't open", with the failure banner and its Try
// again (M24 NF-12 test 2 covers that much). What was not tested: Try again
// after a whole-request failure. It asks again; a second failure is recorded
// again, once (once per load); and once storage answers, the photos are drawn
// and the failure is gone.
//
// This is a test gap, not a defect: it passes against the current
// progress_screen.dart and cannot fail first. Its power is shown by mutants
// (notes.md).
//
// MOCKED: MemberSwitchServer (its whole-request failure is a 500).

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'weight_kg': 80.0, 'weight_goal_kg': 75.0}
        ],
      },
      'weight_logs': {memberA: []},
      'body_measurements': {memberA: []},
    });
  });
  tearDown(resetFailureSink);

  Iterable<String> origins() => reported.map((f) => f.origin);

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openPhotos(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 2600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ProgressScreen())));
    await settle(t);
    final tab = find.descendant(
        of: find.byWidgetPredicate((w) =>
            w is Semantics &&
            w.properties.button == true &&
            w.properties.selected != null),
        matching: find.text('Photos'));
    expect(tab, findsOneWidget, reason: 'premise: the Photos tab');
    await t.ensureVisible(tab);
    await t.pump();
    await t.tap(tab);
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  int signRequests() =>
      server.seen.where((r) => r.target == 'sign/progress-photos').length;

  Iterable<String> photos(WidgetTester t) => t
      .widgetList<Image>(find.byType(Image))
      .map((i) => i.image)
      .whereType<NetworkImage>()
      .map((i) => i.url);

  final retry = find.widgetWithText(TextButton, 'Try again');

  Future<void> tryAgain(WidgetTester t) async {
    await t.ensureVisible(retry);
    await t.pump();
    await t.tap(retry);
    await settle(t);
  }

  testWidgets(
      'the batch request fails: Try again asks again; failing again is '
      'recorded again, once; then the photos are drawn', (t) async {
    server.objects.add('$memberA/front.jpg');
    server.fails.add('POST sign/progress-photos:$memberA');
    await openPhotos(t);
    expect(signRequests(), 1, reason: 'premise: one batch request');
    expect(find.text("Couldn't load some of your photos"), findsOneWidget,
        reason: 'premise: the whole request failed');
    expect(find.text("Couldn't open"), findsNWidgets(3), reason: 'premise');
    expect(origins(), ['ProgressScreen.openPhoto'], reason: 'premise');
    expect(retry, findsOneWidget, reason: 'premise: its Try again');

    await tryAgain(t);
    expect(signRequests(), 2, reason: 'Try again asks storage again');
    expect(find.text("Couldn't load some of your photos"), findsOneWidget);
    expect(find.text("Couldn't open"), findsNWidgets(3));
    expect(find.text('Add'), findsNothing,
        reason: 'a failure is still not "no photo yet"');
    expect(origins(), ['ProgressScreen.openPhoto', 'ProgressScreen.openPhoto'],
        reason: 'the second load failed too: recorded once more');

    server.fails.clear();
    await tryAgain(t);
    expect(signRequests(), 3);
    expect(find.byType(SectionLoadFailure), findsNothing,
        reason: 'storage answered: the failure is gone');
    expect(find.text("Couldn't load some of your photos"), findsNothing);
    expect(photos(t).where((u) => u.contains('$memberA/front.jpg')), isNotEmpty,
        reason: 'the stored front photo is drawn');
    expect(find.text('Add'), findsNWidgets(2),
        reason: 'side and back really are absent');
    expect(origins(), hasLength(2), reason: 'nothing more failed');
    expect(find.textContaining('SECRET'), findsNothing);
    await close(t);
  });
}
