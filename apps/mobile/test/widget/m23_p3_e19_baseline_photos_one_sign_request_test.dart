import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';
import '../support/pump_until.dart';

// Mission 23 · P3 · E-19 · the member's baseline photos were looked for with
// up to 15 sign requests, one after another, on every load of Body Progress
// (3 sides × 5 extensions, each awaited before the next).
//
// They are now asked for in ONE request (`createSignedUrlsResult`), as the
// coach's page asks (R3-19). Each path is still answered on its own: "does
// not exist" is no photo there, any other answer for a path is a failure of
// that side; the request itself failing is a failure of every side.
//
// MOCKED: MemberSwitchServer, which answers the batch sign request as the
// storage API does (one answer per path).
// HOW TO SEE IT FAIL: put back progress_screen.dart's awaited `_openPhoto`
// loop for the baselines: 12 sign requests in the first test.

const _exts = ['jpg', 'jpeg', 'png', 'heic', 'webp'];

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

  /// Every sign request the screen made (no gallery photo is logged here, so
  /// all of them are for the baselines).
  List<SeenRequest> signs() =>
      server.seen.where((r) => r.target.startsWith('sign/')).toList();

  /// URLs of every photo on screen.
  Iterable<String> photos(WidgetTester t) => t
      .widgetList<Image>(find.byType(Image))
      .map((i) => i.image)
      .whereType<NetworkImage>()
      .map((i) => i.url);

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

  testWidgets('every baseline is asked for in ONE sign request, not up to 15',
      (t) async {
    server.objects.addAll(['$memberA/front.png', '$memberA/back.heic']);
    await openPhotos(t);
    expect(signs(), hasLength(1),
        reason: 'THE defect: one awaited request per side and extension');
    final paths = (signs().single.body as Map)['paths'] as List;
    expect(paths.toSet(), {
      for (final side in ['front', 'side', 'back'])
        for (final ext in _exts) '$memberA/$side.$ext',
    });
    expect(signs().single.who, memberA);
    expect(photos(t).where((u) => u.contains('front.png')), hasLength(1));
    expect(photos(t).where((u) => u.contains('back.heic')), hasLength(1));
    expect(find.text('Add'), findsOneWidget, reason: 'the side is absent');
    // (A shown photo's own image cannot load in a widget test, so its slot
    // may read "couldn't open"; the failure banner is the screen's word for
    // a photo it could not open.)
    expect(find.text("Couldn't load some of your photos"), findsNothing,
        reason: 'a path that does not exist is no photo, not a failure');
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets(
      'control: a path the server cannot sign fails its own side only, and '
      'is recorded once', (t) async {
    final handle = t.ensureSemantics();
    server.objects.addAll(['$memberA/front.jpg', '$memberA/side.jpg']);
    server.unsignable.add('$memberA/front.jpg');
    await openPhotos(t);
    expect(origins(), ['ProgressScreen.openPhoto']);
    expect(find.text("Couldn't load some of your photos"), findsOneWidget);
    expect(find.bySemanticsLabel("Front photo, couldn't open"), findsOneWidget);
    expect(find.bySemanticsLabel("Back photo, couldn't open"), findsNothing);
    expect(photos(t).where((u) => u.contains('side.jpg')), hasLength(1));
    expect(find.text('Add'), findsOneWidget, reason: 'the back is absent');
    expect(find.textContaining('SECRET'), findsNothing);
    handle.dispose();
    await close(t);
  });

  testWidgets(
      'the sign request itself failing: no side is "Add", the failure is '
      'said and recorded once', (t) async {
    server.objects.add('$memberA/front.jpg');
    server.fails.add('POST sign/progress-photos:$memberA');
    await openPhotos(t);
    expect(origins(), ['ProgressScreen.openPhoto'],
        reason: 'the failed request, once (it was asked once)');
    expect(find.text("Couldn't load some of your photos"), findsOneWidget);
    expect(find.text("Couldn't open"), findsNWidgets(3),
        reason: 'unknown is not "no photo"');
    expect(find.text('Add'), findsNothing);
    expect(photos(t), isEmpty);
    expect(find.textContaining('SECRET'), findsNothing);
    await close(t);
  });

  testWidgets(
      "A's sign request answers after B signed in: none of A's photos is "
      'shown to B, and nothing is recorded or written as B', (t) async {
    // M23 R2-4: the result of the one request is dropped when the member
    // changed while it was out (the stale check after the batch).
    server.objects.addAll(['$memberA/front.jpg', '$memberB/side.jpg']);
    final hold =
        server.holds['POST sign/progress-photos:$memberA'] = Completer<void>();
    await t.binding.setSurfaceSize(const Size(500, 2600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ProgressScreen())));
    await pumpUntil(t, () => signs().any((r) => r.who == memberA),
        what: "A's sign request");
    await t.runAsync(() => signInAs(memberB));
    await settle(t);
    hold.complete();
    await settle(t);
    final tab = find.descendant(
        of: find.byWidgetPredicate((w) =>
            w is Semantics &&
            w.properties.button == true &&
            w.properties.selected != null),
        matching: find.text('Photos'));
    await t.ensureVisible(tab);
    await t.pump();
    await t.tap(tab);
    await settle(t);
    expect(
        server.answered
            .where((r) => r.key == 'POST sign/progress-photos:$memberA'),
        hasLength(1),
        reason: "premise: A's request was answered, late");
    expect(photos(t).where((u) => u.contains(memberA)), isEmpty,
        reason: "A's photo shown to B");
    expect(
        photos(t).where((u) => u.contains('$memberB/side.jpg')), hasLength(1),
        reason: "B's own");
    expect(reported, isEmpty);
    expect(server.writes().where((w) => w.who == memberB), isEmpty);
    await close(t);
  });
}
