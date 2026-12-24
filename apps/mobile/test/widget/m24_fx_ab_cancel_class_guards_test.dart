import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/classes/data/live_class_service.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/coach_classes_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 24 · FX · REVIEW_I3_AB AB-1, AB-2, AB-3, AB-5: My Classes →
// "Cancel class", with the REAL class service and real sign-ins on one
// device (coach A, coach B).
//
//   AB-1 · the dialog's handler looked up the SnackBar messenger from the list
//          row's context. A reload of the list while the dialog was open
//          replaces the rows, and the lookup threw BEFORE the dialog was
//          popped: the dialog stayed open and the cancel was never sent.
//   AB-2 · nothing tied the cancel to the coach who opened it: a tap after a
//          switch was sent as the next coach, and a failure that came back
//          after a switch was said to the next coach.
//   AB-3 · signed out, cancelClass returned as if it had worked: nothing was
//          sent, nothing said, and the list was refreshed.
//   AB-5 · leaving My Classes while the cancel was in flight: its success path
//          used the screen's `ref` after the screen was disposed, and threw.
//
// The precedent for AB-2 is create_class_screen.dart (stillSignedIn /
// OwnedText / a stop recorded with what the write had answered) and
// home_screen.dart's rate-coach dialog (the owner taken as the dialog opens).
//
// MOCKED: CoachToolsServer (TwoMemberPostgrest's real auth; a write that asks
// for its row back gets one, or none when told to). The class list is an
// override that re-reads on refreshClassesProvider; it does not watch the
// account, so a switch leaves the list on screen (a tap with no rebuild
// between).
// HOW TO SEE IT FAIL: live_class_service.dart and coach_classes_screen.dart
// from cplus-run/mission24/impl/FX/before/.

FitnessClass _aClass() => FitnessClass(
      id: 'k-1',
      title: 'Kettlebell Basics',
      description: '',
      category: ClassCategory.strength,
      status: ClassStatus.upcoming,
      startTime: DateTime.now().add(const Duration(days: 2)),
      durationMinutes: 45,
      capacity: 12,
      bookedCount: 3,
      waitlistCount: 0,
      instructor:
          ClassInstructor(id: memberA, name: 'Nadia', role: 'coach', rating: 0),
      location: 'Studio 2',
      isVirtual: false,
      isBooked: false,
      isWaitlisted: false,
      tags: const [],
    );

const _otherwise = "Couldn't cancel this session — try again in a moment. "
    'If it keeps happening, contact support.';

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  bool isCancel(Sent s) => s.table == 'classes' && s.method == 'PATCH';
  Iterable<Sent> cancels() => server.writes.where(isCancel);
  Iterable<String> switched() => reported
      .where((f) => '${f.error}'.contains('signed-in account changed'))
      .map((f) => f.origin);
  bool recordsTheClass() => reported.any((f) => '$f'.contains('k-1'));

  late ProviderContainer c;
  late Routes routes;

  /// My Classes, pushed over a page (as the coach's tools push it), for A.
  Future<void> open(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 3000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    c = ProviderContainer(overrides: [
      myCreatedClassesProvider.overrideWith((ref) async {
        ref.watch(refreshClassesProvider);
        return [_aClass()];
      }),
    ]);
    addTearDown(c.dispose);
    routes = Routes();
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: pushedPage(routes, const CoachClassesScreen())));
    await t.tap(find.text('go'));
    await settleReal(t);
    expect(find.text('Kettlebell Basics'), findsOneWidget, reason: 'premise');
  }

  Future<void> openDialog(WidgetTester t) async {
    await t.tap(find.text('Cancel'));
    await settleReal(t);
    expect(find.text('Cancel class?'), findsOneWidget, reason: 'premise');
  }

  Future<void> confirm(WidgetTester t) async {
    await t.tap(find.text('Cancel class'));
    await settleReal(t);
  }

  group('AB-1 · the list reloads while the dialog is open', () {
    testWidgets('THE defect: "Cancel class" is still sent, and nothing throws',
        (t) async {
      await open(t);
      await openDialog(t);
      final row = t.element(find.text('Kettlebell Basics'));
      c.read(refreshClassesProvider.notifier).state++;
      await settleReal(t);
      expect(row.mounted, isFalse,
          reason: 'premise: the list was rebuilt; the old row is gone');
      expect(find.text('Cancel class?'), findsOneWidget,
          reason: 'premise: the dialog is still open');
      final refreshed = c.read(refreshClassesProvider);
      await confirm(t);
      expect(t.takeException(), isNull,
          reason: 'THE defect: the lookup from the gone row threw');
      expect(cancels().map((s) => s.who), [memberA],
          reason: 'THE defect: the cancel was never sent');
      expect(find.text('Cancel class?'), findsNothing);
      expect(c.read(refreshClassesProvider), refreshed + 1,
          reason: 'a cancel that worked refreshes the list, as before');
      expect(reported, isEmpty);
      await unmountAll(t);
    });
  });

  group('AB-2 · another coach signs in', () {
    testWidgets(
        'THE defect: a tap after the switch sends nothing as B, says nothing',
        (t) async {
      await open(t);
      await openDialog(t);
      await switchTo(t, memberB);
      await confirm(t);
      expect(t.takeException(), isNull);
      expect(server.writes, isEmpty,
          reason: "THE defect: A's cancel was sent as B: "
              '${server.writes.toList()}');
      expect(find.byType(SnackBar), findsNothing);
      expect(switched(), ['CoachClassesScreen.cancelClass'],
          reason: 'the stop is recorded once');
      expect(reported, hasLength(1));
      expect(recordsTheClass(), isFalse,
          reason: "no record carries A's class id");
      await unmountAll(t);
    });

    for (final (name, how, cause) in [
      ('the server refused it', 'failing', 'SECRET_TABLE refused'),
      ('it matched no row', 'zeroRows', 'matched no row'),
    ]) {
      testWidgets(
          "THE defect: switch while the cancel is in flight and $name: A's "
          'failure is not said to B; recorded once, as a stop', (t) async {
        await open(t);
        await openDialog(t);
        final hold = server.hold(isCancel);
        if (how == 'failing') server.failing = isCancel;
        if (how == 'zeroRows') server.zeroRows = isCancel;
        final before = c.read(refreshClassesProvider);
        await confirm(t);
        expect(cancels().map((s) => s.who), [memberA], reason: 'premise');
        await switchTo(t, memberB);
        hold.complete();
        await settleReal(t);
        expect(t.takeException(), isNull);
        expect(find.byType(SnackBar), findsNothing,
            reason: "THE defect: A's failure was said to B");
        expect(find.textContaining('cancel'), findsNothing);
        expect(reported, hasLength(1), reason: 'recorded once: $reported');
        expect(switched(), ['CoachClassesScreen.cancelClass'],
            reason: 'THE defect: recorded as an ordinary failure');
        expect('${reported.single.error}', contains(cause),
            reason: 'the record keeps how the cancel failed');
        expect(recordsTheClass(), isFalse,
            reason: "no record carries A's class id");
        expect(c.read(refreshClassesProvider), before);
        await unmountAll(t);
      });
    }

    testWidgets(
        "THE defect: switch while A's cancel succeeds: nothing is said or "
        "refreshed for B; the stop is recorded", (t) async {
      await open(t);
      await openDialog(t);
      final hold = server.hold(isCancel);
      final before = c.read(refreshClassesProvider);
      await confirm(t);
      await switchTo(t, memberB);
      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull);
      expect(cancels().map((s) => s.who), [memberA]);
      expect(find.byType(SnackBar), findsNothing);
      expect(c.read(refreshClassesProvider), before,
          reason: "THE defect: B's list was refreshed for A's cancel");
      expect(switched(), ['CoachClassesScreen.cancelClass'],
          reason: 'THE defect: the stop was recorded nowhere');
      expect(recordsTheClass(), isFalse);
      await unmountAll(t);
    });

    testWidgets('control: no switch, a refused cancel is said to A, once',
        (t) async {
      await open(t);
      await openDialog(t);
      server.failing = isCancel;
      final before = c.read(refreshClassesProvider);
      await confirm(t);
      expect(t.takeException(), isNull);
      expect(find.text(_otherwise), findsOneWidget);
      expect(reported.map((f) => f.origin), ['CoachClassesScreen.cancelClass']);
      expect(switched(), isEmpty);
      expect(c.read(refreshClassesProvider), before);
      await unmountAll(t);
    });
  });

  group('AB-3 · signed out', () {
    test('THE defect: cancelClass signed out throws, and sends nothing',
        () async {
      await signOut();
      await expectLater(
          LiveClassService().cancelClass('k-1'), throwsA(isA<StateError>()),
          reason: 'THE defect: it returned as if it had worked');
      expect(server.writes, isEmpty);
    });

    testWidgets(
        'THE defect: My Classes signed out: the cancel is said to have '
        'failed, recorded once, and nothing is refreshed', (t) async {
      await open(t);
      await t.runAsync(signOut);
      await settleReal(t);
      await openDialog(t);
      final before = c.read(refreshClassesProvider);
      await confirm(t);
      expect(t.takeException(), isNull);
      expect(server.writes, isEmpty);
      expect(find.text(_otherwise), findsOneWidget,
          reason: 'THE defect: a cancel that was never sent was said to '
              'nobody');
      expect(reported.map((f) => f.origin), ['CoachClassesScreen.cancelClass'],
          reason: 'THE defect: recorded nowhere');
      expect(c.read(refreshClassesProvider), before,
          reason: 'THE defect: refreshed as if it had worked');
      await unmountAll(t);
    });
  });

  group('AB-5 · My Classes is left while the cancel is in flight', () {
    testWidgets('THE defect: the cancel completes; nothing throws', (t) async {
      await open(t);
      await openDialog(t);
      final hold = server.hold(isCancel);
      await confirm(t);
      expect(cancels(), hasLength(1), reason: 'premise: the cancel was sent');
      expect(routes.open, hasLength(2), reason: 'premise: My Classes on top');
      t.state<NavigatorState>(find.byType(Navigator)).pop();
      await settleReal(t);
      await t.pump(const Duration(seconds: 1));
      expect(find.byType(CoachClassesScreen), findsNothing,
          reason: 'premise: My Classes is gone');
      expect(routes.open, hasLength(1), reason: 'premise: the page under it');
      final before = c.read(refreshClassesProvider);
      hold.complete();
      await settleReal(t);
      expect(t.takeException(), isNull,
          reason: 'THE defect: "ref" was used after the screen was disposed');
      expect(cancels().map((s) => s.who), [memberA]);
      // M24 · REVIEW_FX FX-1: the lists are still refreshed, or My Classes
      // (not autoDispose) shows the cancelled class when it is opened again.
      expect(c.read(refreshClassesProvider), before + 1,
          reason: 'FX-1: the success was not refreshed into the lists');
      expect(find.byType(SnackBar), findsNothing);
      expect(reported, isEmpty);
      await unmountAll(t);
    });
  });
}
