import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/classes/data/live_class_service.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/coach_classes_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

// Mission 24 · B-05a (the decision-free part of M21 B-05).
//
// A coach's "Cancel class" sent `UPDATE classes SET status='cancelled'` without
// asking for the row back, so a write that matched no row (another coach's
// class, a class already gone, RLS) came back as 204 — the same answer as a
// real cancel — and was treated as done. And the dialog awaited the call with
// no `try`: a refused or unsent write was an uncaught error, shown to nobody
// and recorded nowhere, and the list was refreshed as if it had worked.
//
// Now the update asks for its row back and throws when none came back, and the
// dialog records the failure once and says it with the app's failure helper
// (wording reused from the session cancel: see notes.md, owner copy item).
//
// MOCKED: RowCheckingPostgrest (a PATCH answers 204, or `200 []` when rows are
// asked for and none matched, like the hosted PostgREST); signed in.
// HOW TO SEE IT FAIL: live_class_service.dart and coach_classes_screen.dart
// from cplus-run/mission24/impl/I3_AB/before/.

const _uid = '00000000-0000-4000-8000-000000024b05';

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
          ClassInstructor(id: _uid, name: 'Nadia', role: 'coach', rating: 0),
      location: 'Studio 2',
      isVirtual: false,
      isBooked: false,
      isWaitlisted: false,
      tags: const [],
    );

void main() {
  late RowCheckingPostgrest server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  group('LiveClassService.cancelClass', () {
    test('THE defect: a cancel that matched no row is not done', () async {
      server.mode = WriteMode.zeroRows;
      await expectLater(
          LiveClassService().cancelClass('k-1'), throwsA(isA<StateError>()),
          reason: 'THE defect: 0 rows came back as done');
      expect(server.writes, hasLength(1));
      expect(server.writes.single, startsWith('PATCH /rest/v1/classes?'));
      expect(server.writes.single, contains('select=id'),
          reason: 'the row is asked for, so 0 rows can be told apart');
      expect(reported, isEmpty,
          reason: 'the service throws; its caller records it, once');
    });

    test('control: a cancel that matched its row completes', () async {
      server.mode = WriteMode.oneRow;
      await LiveClassService().cancelClass('k-1');
      expect(server.writes, hasLength(1));
      expect(server.writes.single, contains('id=eq.k-1'));
      expect(server.writes.single, contains('coach_id=eq.$_uid'));
      expect(server.writes.single, contains('"status":"cancelled"'));
    });

    test('control: a refused cancel still throws', () async {
      server.mode = WriteMode.serverError;
      await expectLater(
          LiveClassService().cancelClass('k-1'), throwsA(anything));
    });
  });

  group('My Classes · Cancel class', () {
    Future<ProviderContainer> open(WidgetTester t) async {
      await t.binding.setSurfaceSize(const Size(420, 1200));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(ProviderScope(
        overrides: [
          myCreatedClassesProvider.overrideWith((ref) async => [_aClass()]),
        ],
        child: const MaterialApp(home: CoachClassesScreen()),
      ));
      for (var i = 0; i < 4; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('Kettlebell Basics'), findsOneWidget, reason: 'premise');
      return ProviderScope.containerOf(
          t.element(find.byType(CoachClassesScreen)));
    }

    Future<void> cancel(WidgetTester t) async {
      await t.tap(find.text('Cancel'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      expect(find.text('Cancel class?'), findsOneWidget, reason: 'premise');
      await t.tap(find.text('Cancel class'));
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    const otherwise = "Couldn't cancel this session — try again in a moment. "
        'If it keeps happening, contact support.';
    const network =
        "Couldn't cancel this session — check your connection and try again.";

    for (final (name, mode, said) in [
      (
        'THE defect: a cancel that matched no row',
        WriteMode.zeroRows,
        otherwise
      ),
      ('THE defect: a refused cancel', WriteMode.serverError, otherwise),
      (
        'THE defect: a cancel that never reached the server',
        WriteMode.network,
        network
      ),
    ]) {
      testWidgets('$name is said, recorded once, and nothing is refreshed',
          (t) async {
        final c = await open(t);
        final before = c.read(refreshClassesProvider);
        server.mode = mode;
        await cancel(t);
        expect(t.takeException(), isNull,
            reason: 'THE defect: the failure was an uncaught error');
        expect(server.writes, hasLength(1), reason: 'premise: one cancel sent');
        expect(find.text(said), findsOneWidget,
            reason: 'THE defect: a failed cancel was said to nobody');
        expect(
            reported.map((f) => f.origin), ['CoachClassesScreen.cancelClass'],
            reason: 'THE defect: recorded nowhere; now recorded once');
        expect(c.read(refreshClassesProvider), before,
            reason: 'the list is not refreshed as if it had worked');
        expect(find.text('Cancel class?'), findsNothing,
            reason: 'the dialog is closed, as before');
      });
    }

    testWidgets(
        'control: a cancel that worked refreshes the list, says nothing',
        (t) async {
      final c = await open(t);
      final before = c.read(refreshClassesProvider);
      server.mode = WriteMode.oneRow;
      await cancel(t);
      expect(t.takeException(), isNull);
      expect(server.writes, hasLength(1));
      expect(c.read(refreshClassesProvider), before + 1);
      expect(find.byType(SnackBar), findsNothing);
      expect(reported, isEmpty);
    });
  });
}
