import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart'
    show clientDetailProvider, myProgramsProvider;
import 'package:circle_fitness/features/coach/domain/package_provider.dart'
    show clientScheduleProvider;
import 'package:circle_fitness/features/coach/presentation/coach_copilot_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show coachClientsProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 18 · CL-7 (completeness sweep): Coach Copilot's "Approve & assign".
//
// Approve runs three writes: create a programme, add the session to it,
// assign it. It caught every failure with `catch (e) { 'Assign failed.' }`:
//   * nothing was recorded (the house rule: every caught failure is
//     reported);
//   * the coach's Programs list and the client's page were never re-read, so
//     the new programme and the assignment did not appear until a restart —
//     and a failure after the first write left a programme the list hid;
//   * nothing checked between the awaits that the coach who approved was
//     still the one signed in (the P0-FL-59f rule the program builder
//     follows): the later writes went out as whoever was.
// Now: reported as `CoachCopilotScreen._approve`; Programs re-read once a
// programme exists, the client's detail and schedule once it is assigned;
// each later write stops if the account changed. The words on screen are
// unchanged. Cleaning up a partial failure's programme is C1 (atomicity), not
// here.
//
// Harness: the Copilot screen as in coach_copilot_engine_failures_test.dart,
// on the shared signed-in fake (support/row_checking_postgrest.dart). MOCKED.
// HOW TO SEE IT FAIL: coach_copilot_screen.dart from
// cplus-run/mission18/before_copies/cl7/ (failfirst/m18_cl7_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000018c7';
const _clientId = '00000000-0000-4000-8000-00000000c7c7';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// Write paths (table names) that answer 500.
  final failing = <String>{};

  /// Held until completed: `POST workout_programs`.
  Completer<void>? holdCreate;

  /// review_post PL-6: the session's write answers only after this long, and
  /// is listed in [answered] once it has.
  Duration? slowAdd;
  final answered = <String>[];

  http.StreamedResponse _json(http.BaseRequest r, int status, Object? body) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});

  @override
  void reset() {
    super.reset();
    failing.clear();
    holdCreate = null;
    slowAdd = null;
    answered.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final table = path.split('/').last;
    if (path.endsWith('/rpc/get_client_assessment')) {
      return _json(request, 200, [
        {
          'client_id': _clientId,
          'has_assessment': true,
          'fitness_goal': 'lose_fat',
          'experience_level': 'Beginner',
          'training_location': 'home',
          'has_injuries': false,
          'injury_locations': '',
        },
      ]);
    }
    if (path.endsWith('/rpc/generate_workout')) {
      return _json(request, 200, {
        'selected': [
          {'name': 'Goblet squat', 'score': 80, 'pattern': 'squat'},
        ],
        'trace': [],
      });
    }
    if (path.contains('/rpc/')) return _json(request, 200, null);
    if (request.method == 'POST' && failing.contains(table)) {
      writes.add('POST $table');
      return _json(request, 500, {'message': 'unavailable', 'code': 'XX000'});
    }
    if (request.method == 'POST' &&
        table == 'program_workouts' &&
        slowAdd != null) {
      await Future<void>.delayed(slowAdd!);
      final answer = await super.send(request);
      answered.add(table);
      return answer;
    }
    if (request.method == 'POST' && table == 'workout_programs') {
      writes.add('POST $table');
      if (holdCreate != null) await holdCreate!.future;
      return _json(request, 201, {'id': 'prog-1', 'name': 'Copilot session'});
    }
    return super.send(request);
  }

  /// The tables written, in order.
  List<String> get written => [
        for (final w in writes)
          if (w.startsWith('POST '))
            w.split(' ')[1].split('?').first.split('/').last
      ];
}

final _server = _Server();

Future<void> _io(WidgetTester t) async {
  for (var i = 0; i < 4; i++) {
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pump();
  }
}

void main() {
  final reported = <String>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(_server);
  });

  setUp(() {
    _server.reset();
    reported.clear();
    setFailureSink((f) => reported.add(f.origin));
  });
  tearDown(resetFailureSink);

  /// Reads of each list Approve changes.
  late Map<String, int> reads;
  final programsReadAfter = <List<String>>[];

  Future<void> generate(WidgetTester t) async {
    reads = {'programs': 0, 'detail': 0, 'schedule': 0};
    programsReadAfter.clear();
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(800, 2400);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
        coachClientsProvider.overrideWith((ref) async => [
              {'id': _clientId, 'first_name': 'Jordan', 'last_name': 'Test'},
            ]),
        myProgramsProvider.overrideWith((ref) async {
          reads['programs'] = reads['programs']! + 1;
          programsReadAfter.add([..._server.answered]);
          return const [];
        }),
        clientDetailProvider(_clientId).overrideWith((ref) async {
          reads['detail'] = reads['detail']! + 1;
          return const {};
        }),
        clientScheduleProvider(_clientId).overrideWith((ref) async {
          reads['schedule'] = reads['schedule']! + 1;
          return null;
        }),
      ],
      child: const MaterialApp(home: CoachCopilotScreen()),
    ));
    // Programs and the client's page, open elsewhere in the app.
    final app =
        ProviderScope.containerOf(t.element(find.byType(CoachCopilotScreen)));
    for (final sub in [
      app.listen(myProgramsProvider, (_, __) {}),
      app.listen(clientDetailProvider(_clientId), (_, __) {}),
      app.listen(clientScheduleProvider(_clientId), (_, __) {}),
    ]) {
      addTearDown(sub.close);
    }
    await _io(t);
    await t.tap(find.text('Jordan Test'));
    await _io(t);
    await t.tap(find.text('Generate recommendation'));
    await _io(t);
    expect(find.text('Approve & assign'), findsOneWidget,
        reason: 'premise: a recommendation to approve');
    expect(reads, {'programs': 1, 'detail': 1, 'schedule': 1},
        reason: 'premise: each list read once');
  }

  Future<void> approve(WidgetTester t) async {
    await t.ensureVisible(find.text('Approve & assign'));
    await t.tap(find.text('Approve & assign'));
    await _io(t);
  }

  testWidgets('approved: Programs and the client page re-read', (t) async {
    await generate(t);
    _server.slowAdd = const Duration(milliseconds: 120);
    await approve(t);
    // The slow add's timer is on the test's clock.
    await t.pump(const Duration(milliseconds: 150));
    await _io(t); // what follows it
    expect(
        _server.written.take(3),
        [
          'workout_programs',
          'program_workouts',
          'workout_program_assignments',
        ],
        reason: "premise: the three writes (then the client's notice)");
    expect(find.text('Assigned to Jordan ✓'), findsOneWidget,
        reason: 'premise: assigned');
    expect(reads, {'programs': 2, 'detail': 2, 'schedule': 2},
        reason: 'THE defect: the new programme and the assignment did not '
            'appear until a restart');
    // review_post PL-6: Programs counts the programme's workouts; read before
    // the session was added, it said "0 workouts".
    expect(programsReadAfter.last, contains('program_workouts'),
        reason: 'Programs is re-read once the session is added (it was '
            're-read while the add was in flight)');
    expect(reported, isEmpty);
  });

  testWidgets(
      'failing after the programme is created: recorded, and Programs shows '
      'the programme that exists', (t) async {
    await generate(t);
    _server.failing.add('program_workouts');
    await approve(t);
    expect(_server.written, ['workout_programs', 'program_workouts'],
        reason: 'premise: the second write failed, nothing was assigned');
    expect(find.text('Assign failed.'), findsOneWidget,
        reason: 'the words are unchanged');
    expect(reported, ['CoachCopilotScreen._approve'],
        reason: 'THE defect: the failure was recorded nowhere');
    expect(reads, {'programs': 2, 'detail': 1, 'schedule': 1},
        reason: 'the programme exists: Programs hid it until a restart. '
            'Nothing was assigned, so the client page is not re-read');
  });

  testWidgets('control: failing on the first write re-reads nothing',
      (t) async {
    await generate(t);
    _server.failing.add('workout_programs');
    await approve(t);
    expect(_server.written, ['workout_programs']);
    expect(find.text('Assign failed.'), findsOneWidget);
    expect(reported, ['CoachCopilotScreen._approve']);
    expect(reads, {'programs': 1, 'detail': 1, 'schedule': 1});
  });

  // It signs the seeded account out, and signs it back in after (review_post
  // PT-6: it had to be last, and a random order broke the file).
  testWidgets(
      'signed out while the programme is being created: nothing more is '
      'written', (t) async {
    addTearDown(() => restoreSeededSession(_server));
    await generate(t);
    _server.holdCreate = Completer<void>();
    await t.ensureVisible(find.text('Approve & assign'));
    await t.tap(find.text('Approve & assign'));
    await _io(t);
    expect(_server.written, ['workout_programs'], reason: 'premise: held');
    await t.runAsync(() => Supabase.instance.client.auth.signOut());
    _server.holdCreate!.complete();
    await _io(t);
    expect(_server.written, ['workout_programs'],
        reason: 'THE defect: the session and the assignment went out after '
            'the account that approved had left');
    expect(reported, contains('CoachCopilotScreen._approve'),
        reason: 'the stop is recorded');
  });
}
