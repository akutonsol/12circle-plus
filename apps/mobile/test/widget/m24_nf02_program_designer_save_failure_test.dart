// Mission 24 · M23-NF-02 · the Program Designer told a coach "Save failed —
// apply migration 093." when the program did not save.
//
// dynamic_program_builder_screen.dart's `_create` said that for every failed
// save: a developer's step, shown to a coach (the class of M21 C-10, which
// M23 fixed on Continuous Coaching). It now says the app's own failure
// sentence, `couldntMessage('create the program', error)`
// (section_load_failure.dart), in the failure colour it had. "create the
// program" is the phrase the hand-built Program Builder already says for the
// same failure (program_builder_screen.dart `_createFailedMessage`, "Couldn't
// create the program — check your connection and try again."), and the
// connection hint is said only for a failure that IS the connection: the
// service now leaves the caught error in `lastError`, as it does for the
// feedback save (M23-NF-10).
//
// Harness: the real screen over the real CoachProgramService and the
// row-checking PostgREST, signed in as a coach (m17_program_designer_test's
// overrides). MOCKED.
// HOW TO SEE IT FAIL: the worktree's dynamic_program_builder_screen.dart and
// coach_program_service.dart before M24 (logs/NF-02_before.log).
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/presentation/dynamic_program_builder_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart'
    show PostgrestException, User;

import '../support/row_checking_postgrest.dart';

const _uid = '00000000-0000-4000-8000-0000000cc002';

const _warn = Color(0xFFF59E0B);

const _offline =
    "Couldn't create the program — check your connection and try again.";
const _generic = "Couldn't create the program — try again in a moment. "
    'If it keeps happening, contact support.';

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

enum _Save { ok, offline, refused, unexpected }

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  _Save save = _Save.ok;
  int inserts = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.endsWith('/rest/v1/rpc/plan_program')) {
      return _json(_plan, 200, request);
    }
    if (path.endsWith('/rest/v1/rpc/snapshot_program_version')) {
      return _json(null, 200, request);
    }
    if (request.method == 'POST' &&
        path.endsWith('/rest/v1/workout_programs')) {
      inserts++;
      switch (save) {
        case _Save.offline:
          throw http.ClientException('Connection refused', request.url);
        case _Save.refused:
          return _json({'message': 'refused', 'code': '42501'}, 403, request);
        case _Save.unexpected:
          throw StateError('something else went wrong');
        case _Save.ok:
          return _json({'id': 'prog-$inserts', 'name': 'P'}, 201, request);
      }
    }
    return super.send(request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  final server = _Server();
  final failures = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server
      ..reset()
      ..save = _Save.ok
      ..inserts = 0;
    failures.clear();
    setFailureSink(failures.add);
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
    }
  }

  Future<void> planAndCreate(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 4000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(User(
            id: _uid,
            appMetadata: const {},
            userMetadata: const {},
            aud: 'authenticated',
            createdAt: '2026-11-01T00:00:00Z')),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
        coachProgramServiceProvider.overrideWithValue(CoachProgramService()),
        myProgramsProvider.overrideWith((ref) async => const []),
      ],
      child: const MaterialApp(home: DynamicProgramBuilderScreen()),
    ));
    await settle(t);
    await t.tap(find.text('Plan program'));
    await settle(t);
    expect(find.text('Accumulation'), findsWidgets, reason: 'premise');
    await t.tap(find.text('Create program (v1)'));
    await settle(t);
    expect(server.inserts, 1, reason: 'premise: the save was sent');
  }

  Color? colourOf(WidgetTester t, String text) =>
      t.widget<Text>(find.text(text)).style?.color;

  Iterable<AppFailure> recorded() => failures
      .where((f) => f.origin == 'CoachProgramService.createEngineProgram');

  void noDeveloperStep() {
    expect(find.textContaining('migration'), findsNothing,
        reason: 'THE defect: "Save failed — apply migration 093."');
    expect(find.textContaining('Program saved'), findsNothing);
  }

  testWidgets('offline: the app\'s sentence with the connection hint',
      (t) async {
    server.save = _Save.offline;
    await planAndCreate(t);
    noDeveloperStep();
    expect(find.text(_offline), findsOneWidget);
    expect(colourOf(t, _offline), _warn, reason: 'said as a failure');
    expect(recorded(), hasLength(1));
    expect(recorded().single.error, isA<http.ClientException>());
  });

  testWidgets('a refused save: the app\'s sentence, the generic hint',
      (t) async {
    server.save = _Save.refused;
    await planAndCreate(t);
    noDeveloperStep();
    expect(find.text(_generic), findsOneWidget);
    expect(colourOf(t, _generic), _warn, reason: 'said as a failure');
    expect(recorded(), hasLength(1));
    expect(recorded().single.error, isA<PostgrestException>());
  });

  testWidgets('an unexpected error: the generic hint', (t) async {
    server.save = _Save.unexpected;
    await planAndCreate(t);
    noDeveloperStep();
    expect(find.text(_generic), findsOneWidget);
    expect(colourOf(t, _generic), _warn);
    expect(recorded(), hasLength(1));
  });

  testWidgets(
      'offline, then saved on a second tap: the program is saved, said '
      'as before', (t) async {
    server.save = _Save.offline;
    await planAndCreate(t);
    expect(find.text(_offline), findsOneWidget, reason: 'premise');
    server.save = _Save.ok;
    await t.tap(find.text('Create program (v1)'));
    await settle(t);
    expect(server.inserts, 2);
    expect(find.text(_offline), findsNothing);
    expect(find.textContaining('Program saved (v1)'), findsOneWidget);
  });

  testWidgets('control: a saved program reads as before, as success',
      (t) async {
    await planAndCreate(t);
    final saved = find.textContaining('Program saved (v1)');
    expect(saved, findsOneWidget);
    expect(t.widget<Text>(saved).style?.color, const Color(0xFF10B981));
    expect(find.textContaining("Couldn't"), findsNothing);
    expect(recorded(), isEmpty);
  });
}
