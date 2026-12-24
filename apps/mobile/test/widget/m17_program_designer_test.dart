import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/presentation/dynamic_program_builder_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show User;

import '../support/row_checking_postgrest.dart';

// Mission 17 · the coach's Program Designer (/program-designer).
//
// WK-1  A program created (or its week 1 generated) here did not refresh
//       `myProgramsProvider`: Programs still said "No programs yet" and the
//       Assign sheet still counted 0 training days, for the life of the app.
//       The hand-built path refreshes it (program_builder_screen.dart
//       `_refreshProgramDays`: "a write to a program's workouts makes it out of
//       date").
// WK-2  "Create program (v1)" stayed enabled after the program was saved: a
//       second tap saved a second, identical program. And a failure of the v1
//       snapshot AFTER the program row was inserted was swallowed into "Save
//       failed", so a retry saved it again (the duplicate the M15 assign fix
//       describes).
// WK-3  A failed "Plan program" said nothing and erased the plan on screen
//       (`catch (_) { return null; }`, then `_plan = null`).
//
// MOCKED: a fake service for the screen; a fake PostgREST for the service.
//
// HOW TO SEE IT FAIL: the two files in cplus-run/mission17/before_copies/wk123/
// (failfirst/m17_wk123_prefix.log). The review fix (the programme's days re-read
// after week 1): dynamic_program_builder_screen.dart from
// cplus-run/mission17/before_copies/revwk/ (failfirst/m17_revwk_prefix.log).

const _plan = {
  'mesocycles': [
    {
      'name': 'Accumulation',
      'weeks': [1, 4],
      'volume_target': 1.0,
      'intensity_target': 7
    }
  ],
  'weeks': [
    {
      'week': 1,
      'phase': 'Accumulation',
      'volume_multiplier': 1.0,
      'intensity': 7,
      'split': ['Push', 'Pull', 'Legs']
    }
  ],
};

const _complete = {
  'week': 1,
  'sessions_created': 3,
  'sessions': [
    {'session': 'Push', 'exercises': 5},
    {'session': 'Pull', 'exercises': 5},
    {'session': 'Legs', 'exercises': 5},
  ],
};

class _FakeSvc extends Fake implements CoachProgramService {
  /// Answers to successive planProgram calls (null: the plan failed).
  final plans = <Map<String, dynamic>?>[];
  int creates = 0;

  @override
  Future<Map<String, dynamic>?> planProgram(
          Map<String, dynamic> strategy) async =>
      // A fresh map per answer, as a decoded RPC answer is.
      plans.isEmpty ? Map<String, dynamic>.from(_plan) : plans.removeAt(0);

  @override
  Future<String?> createEngineProgram(
      Map<String, dynamic> strategy, Map<String, dynamic> plan,
      {String? name}) async {
    creates++;
    return 'prog-$creates';
  }

  @override
  Future<Map<String, dynamic>?> materializeWeek(
          String programId, int week, Map<String, dynamic> context) async =>
      _complete;
}

/// A PostgREST for [CoachProgramService.createEngineProgram]: the insert
/// answers its row; the v1 snapshot RPC fails when [snapshotFails].
class _Server extends RowCheckingPostgrest {
  _Server() : super('00000000-0000-4000-8000-0000000017b1');
  bool snapshotFails = false;
  int inserts = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (request.method == 'POST' &&
        path.endsWith('/rest/v1/workout_programs')) {
      inserts++;
      return _answer('{"id":"prog-$inserts","name":"P"}', 201, request);
    }
    if (path.endsWith('/rest/v1/rpc/snapshot_program_version')) {
      return snapshotFails
          ? _answer('{"message":"refused","code":"XX000"}', 500, request)
          : _answer('null', 200, request);
    }
    if (path.endsWith('/rest/v1/rpc/plan_program')) {
      return _answer('{"message":"refused","code":"XX000"}', 500, request);
    }
    return super.send(request);
  }

  http.StreamedResponse _answer(String body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(body.codeUnits), status,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  late List<AppFailure> reported;

  /// Reads of each programme's days (programWorkoutsProvider), by id.
  final dayReads = <String, int>{};

  setUp(() {
    dayReads.clear();
    reported = [];
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<(_FakeSvc, ProviderContainer, List<int>)> pump(WidgetTester t,
      {bool generation = true}) async {
    final svc = _FakeSvc();
    t.view.physicalSize = const Size(1200, 4000);
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    final programReads = [0];
    final container = ProviderContainer(overrides: [
      // A builder of the programme opened before (review F1): its days.
      programWorkoutsProvider.overrideWith((ref, id) async {
        dayReads[id] = (dayReads[id] ?? 0) + 1;
        return const [];
      }),
      currentUserProvider.overrideWithValue(User(
          id: 'coach-1',
          appMetadata: const {},
          userMetadata: const {},
          aud: 'authenticated',
          createdAt: '2026-11-01T00:00:00Z')),
      currentUserProfileProvider
          .overrideWith((ref) async => {'id': 'coach-1', 'role': 'coach'}),
      coachProgramServiceProvider.overrideWithValue(svc),
      myProgramsProvider.overrideWith((ref) async {
        programReads[0]++;
        return const [];
      }),
    ]);
    addTearDown(container.dispose);
    // Programs is open in the coach's stack, as it is when they come from it.
    container.listen(myProgramsProvider, (_, __) {});
    await t.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
          home: DynamicProgramBuilderScreen(engineWeekGeneration: generation)),
    ));
    await t.pumpAndSettle();
    return (svc, container, programReads);
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.tap(f);
    await t.pumpAndSettle();
  }

  group('WK-1 · Programs follows what the Designer saved', () {
    testWidgets('creating the program re-reads the coach\'s programs',
        (t) async {
      final (_, _, reads) = await pump(t);
      final before = reads[0];
      await tap(t, find.text('Plan program'));
      await tap(t, find.text('Create program (v1)'));
      expect(reads[0], greaterThan(before),
          reason: 'THE defect: Programs kept "No programs yet"');
    });

    testWidgets(
        'generating week 1 re-reads them (the Assign sheet counts its '
        'training days)', (t) async {
      final (_, _, reads) = await pump(t);
      await tap(t, find.text('Plan program'));
      await tap(t, find.text('Create program (v1)'));
      final afterCreate = reads[0];
      await tap(t, find.byKey(const ValueKey('generate-week-1')));
      expect(find.textContaining('Week 1 is ready'), findsOneWidget);
      expect(reads[0], greaterThan(afterCreate),
          reason: 'THE defect: the Assign sheet kept 0 training days');
    });
  });

  // Review of WK-1 (Mission 17, workout F1): the hand-built path refreshes a
  // programme's days with its list (_refreshProgramDays); generating week 1
  // refreshed only the list, so a builder of the programme opened before (a
  // Replace) kept its old days for the life of the app.
  testWidgets('generating week 1 re-reads the programme\'s days', (t) async {
    final (_, container, _) = await pump(t);
    await tap(t, find.text('Plan program'));
    await tap(t, find.text('Create program (v1)'));
    // Its builder, open elsewhere in the coach's stack.
    final days =
        container.listen(programWorkoutsProvider('prog-1'), (_, __) {});
    addTearDown(days.close);
    await t.pumpAndSettle();
    expect(dayReads['prog-1'], 1, reason: 'premise: read once');
    await tap(t, find.byKey(const ValueKey('generate-week-1')));
    expect(find.textContaining('Week 1 is ready'), findsOneWidget);
    expect(dayReads['prog-1'], 2,
        reason: 'THE defect: the builder kept the days from before');
  });

  group('WK-2 · one program per plan', () {
    testWidgets('a second tap after the save does not save it again',
        (t) async {
      final (svc, _, _) = await pump(t);
      await tap(t, find.text('Plan program'));
      await tap(t, find.text('Create program (v1)'));
      expect(svc.creates, 1);
      final again = find.text('Create program (v1)');
      if (again.evaluate().isNotEmpty) await tap(t, again);
      expect(svc.creates, 1,
          reason: 'THE defect: a second identical program was saved');
      expect(find.text('Program saved'), findsOneWidget);
      // Review (Mission 17, workout F4): the button itself, pressed again —
      // not only the label checked.
      await tap(t, find.text('Program saved'));
      expect(svc.creates, 1, reason: 'the saved button saves nothing');
    });

    testWidgets('control: a new plan can be saved as a new program', (t) async {
      final (svc, _, _) = await pump(t);
      await tap(t, find.text('Plan program'));
      await tap(t, find.text('Create program (v1)'));
      await tap(t, find.text('Plan program'));
      await tap(t, find.text('Create program (v1)'));
      expect(svc.creates, 2);
    });
  });

  group('WK-3 · a failed plan', () {
    testWidgets('says so and keeps the plan already on screen', (t) async {
      final (svc, _, _) = await pump(t);
      await tap(t, find.text('Plan program'));
      expect(find.text('Accumulation'), findsWidgets, reason: 'premise');
      svc.plans.add(null); // the next plan fails
      await tap(t, find.text('Plan program'));
      expect(find.text('Accumulation'), findsWidgets,
          reason: 'THE defect: the plan on screen was erased');
      expect(find.textContaining('Planning failed'), findsOneWidget,
          reason: 'THE defect: nothing was said');
    });
  });

  group('the service (fake PostgREST)', () {
    late _Server server;

    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      server = _Server();
      await initSignedInSupabase(server);
    });

    setUp(() {
      server.reset();
      server.snapshotFails = false;
      server.inserts = 0;
    });

    test(
        'WK-2 · a program saved before its snapshot failed is returned, and '
        'the failure is reported', () async {
      server.snapshotFails = true;
      final id = await CoachProgramService().createEngineProgram(
          {'program_type': 'Strength'}, {'duration_weeks': 8});
      expect(id, 'prog-1',
          reason: 'THE defect: "Save failed" for a program that was saved');
      expect(server.inserts, 1);
      expect(reported.map((f) => f.origin),
          contains('CoachProgramService.snapshotProgramVersion'));
    });

    test('control: a full save returns the id and reports nothing', () async {
      final id = await CoachProgramService().createEngineProgram(
          {'program_type': 'Strength'}, {'duration_weeks': 8});
      expect(id, 'prog-1');
      expect(reported, isEmpty);
    });

    test('WK-3 · a failed plan is reported, not swallowed', () async {
      final plan =
          await CoachProgramService().planProgram({'program_type': 'Strength'});
      expect(plan, isNull);
      expect(reported.map((f) => f.origin),
          contains('CoachProgramService.planProgram'),
          reason: 'THE defect: the failure was swallowed');
    });
  });
}
