import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/create_exercise_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · B7 · D-17 (M26-TIA-3). The two cases of
// m26_follow2_exercise_save_steps_follow_account_test.dart named "its answer
// is lost" (:329 the create, :339 an edit's own update) make the fake answer
// `failing`: 500 with code XX000, a definite refusal. No reply was dropped.
//
// Here the same cases with a TRULY lost reply: the server takes the write
// (held, then answered: it is made), and the answer never reaches the app
// (`http.ClientException`). The expected outcomes are the M26 file's own:
// A's new library lists are read again after A -> B -> A, and nothing after
// A -> B. The M26 file is not changed.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; the write
// held), the two library lists counted on every generation's container.
// HOW TO SEE IT FAIL: the `b_create_*` / `b_edit_*` mutants (B7
// logs/mut_b_*.log): a network failure is taken for "nothing was written"
// and nothing is read. The M26 file (a refusal) passes them; this one fails.

/// The coach's base page, with Create Exercise pushed as the app pushes it.
class _App extends StatefulWidget {
  const _App();
  @override
  State<_App> createState() => _AppState();
}

class _AppState extends State<_App> {
  late final GoRouter _router = GoRouter(routes: [
    GoRoute(
        path: '/',
        builder: (_, __) => Scaffold(body: Consumer(builder: (context, ref, _) {
              ref.watch(myExercisesProvider);
              ref.watch(globalApprovedExercisesProvider);
              return Column(children: [
                TextButton(
                    onPressed: () => context.push('/create'),
                    child: const Text('open create')),
                TextButton(
                    onPressed: () {
                      ref.read(editingExerciseProvider.notifier).state = 'ex-1';
                      context.push('/create');
                    },
                    child: const Text('open edit')),
              ]);
            }))),
    GoRoute(path: '/create', builder: (_, __) => const CreateExerciseScreen()),
  ]);

  @override
  void dispose() {
    _router.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      MaterialApp.router(routerConfig: _router);
}

/// [CoachToolsServer] that drops the answer of the requests [dropped] names:
/// the server has made them; the app gets a transport error instead.
class _Lost extends CoachToolsServer {
  bool Function(Sent) dropped = (_) => false;

  @override
  void reset() {
    super.reset();
    dropped = (_) => false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.startsWith('/auth/v1/')) return super.send(request);
    final at = log.length;
    final answer = super.send(request);
    final sent = log[at];
    final response = await answer; // made: the server has answered
    if (dropped(sent)) {
      await response.stream.drain<void>();
      throw http.ClientException(
          'Connection closed before full header was received', request.url);
    }
    return response;
  }
}

bool _exercisePatch(Sent s) =>
    s.table == 'custom_exercises' && s.method == 'PATCH';
bool _exercisePost(Sent s) =>
    s.table == 'custom_exercises' && s.method == 'POST';

void main() {
  final server = _Lost();
  final reported = <AppFailure>[];
  final lists = <String, int>{};

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    lists.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'coach'},
    ];
  });
  tearDown(resetFailureSink);

  int listReads(String which) => lists[which] ?? 0;
  List<int> bothLists() => [listReads('mine'), listReads('global')];

  final overrides = <Override>[
    myExercisesProvider.overrideWith((ref) async {
      lists['mine'] = listReads('mine') + 1;
      return const <ExerciseDetail>[];
    }),
    globalApprovedExercisesProvider.overrideWith((ref) async {
      lists['global'] = listReads('global') + 1;
      return const <ExerciseDetail>[];
    }),
  ];

  void seedExercise() {
    server.tables['custom_exercises'] = [
      {
        'id': 'ex-1',
        'coach_id': memberA,
        'name': 'Goblet squat',
        'category': 'Strength',
        'muscle_group': 'Chest',
        'equipment': 'Barbell',
        'difficulty': 'Intermediate',
        'instructions': ['Stand tall'],
        'visibility': 'private',
        'content_status': 'approved',
      }
    ];
  }

  Future<void> open(WidgetTester t, {required bool edit}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2600);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(AccountScope(overrides: overrides, child: const _App()));
    await settleReal(t);
    await t.tap(find.text(edit ? 'open edit' : 'open create'));
    await settleReal(t);
    final name = find.widgetWithText(TextFormField, 'Exercise Name *');
    if (edit) {
      await pumpUntil(t, () => find.text('Goblet squat').evaluate().isNotEmpty,
          what: 'the prefill', step: const Duration(milliseconds: 50));
    } else {
      await t.enterText(name, 'A goblet squat');
      await t.pump();
    }
  }

  Future<Completer<void>> saveHeld(
      WidgetTester t, bool Function(Sent) match) async {
    server.dropped = match;
    final hold = server.hold(match);
    addTearDown(() {
      if (!hold.isCompleted) hold.complete();
    });
    await t.tap(find.text('Save'));
    await pumpUntil(t, () => server.log.any(match), what: 'the step is out');
    expect(server.log.where(match).single.who, memberA,
        reason: 'premise: as A');
    expect(server.writesBy(memberB), isEmpty, reason: 'premise');
    return hold;
  }

  final lost =
      <(String, String, Future<Completer<void>> Function(WidgetTester))>[
    (
      'the create',
      'createExercise',
      (t) async {
        await open(t, edit: false);
        return saveHeld(t, _exercisePost);
      }
    ),
    (
      "an edit's own update",
      'updateExercise',
      (t) async {
        seedExercise();
        await open(t, edit: true);
        return saveHeld(t, _exercisePatch);
      }
    ),
  ];

  /// The write is made, its reply lost, and the failure recorded as one.
  Future<void> answered(
      WidgetTester t, Completer<void> hold, String method) async {
    hold.complete();
    await pumpUntil(t, () => reported.any((f) => f.origin.endsWith('.$method')),
        what: 'the failed $method', step: const Duration(milliseconds: 50));
    await settleReal(t);
    expect(
        reported.any((f) =>
            f.origin.endsWith('.$method') && f.error is http.ClientException),
        isTrue,
        reason: 'premise: recorded as a lost reply, not a refusal');
  }

  for (final (step, method, toHeld) in lost) {
    testWidgets(
        'THE defect: A -> B -> A while $step is out, its reply lost: A\'s '
        'NEW library lists are read again', (t) async {
      final hold = await toHeld(t);
      await switchTo(t, memberB);
      await switchTo(t, memberA);
      expect(find.text('open create'), findsOneWidget,
          reason: "premise: A's new generation, at its base page");
      final before = bothLists();
      final writes = server.writes.length;
      await answered(t, hold, method);
      expect(bothLists(), [before[0] + 1, before[1] + 1],
          reason: 'FOLLOW3 (REVIEW_FOLLOW2 F3): the row may be made though '
              'no reply came');
      expect(server.writes.length, writes,
          reason: 'the remaining steps are still not made');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: A -> B while $step is out, its reply lost: nothing is read '
        'again', (t) async {
      final hold = await toHeld(t);
      await switchTo(t, memberB);
      final before = bothLists();
      await answered(t, hold, method);
      expect(bothLists(), before);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  }
}
