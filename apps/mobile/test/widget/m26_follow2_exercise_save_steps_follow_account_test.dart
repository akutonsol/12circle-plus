import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/create_exercise_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · FOLLOW2 · REVIEW_W1 W1-N2: Create Exercise's Save checks the
// account between its steps. W1 made the refresh after the LAST step follow
// the account, but a stop at an EARLIER check still returned before any
// refresh. After A -> B -> A while a step was out, A is signed in again, the
// screen that was saving is gone, and A's new generation had read the library
// before that step landed: it kept the old lists, though the row was saved.
// (A switch that is still B's when the step lands needs nothing: A's next
// generation reads after the write. So nothing is read then.)
//
// Every stop after the row is saved now reads the library again, through the
// same `refreshForAccount`. The remaining steps are still not made.
//
// Two of the save's checks cannot be reached after a switch, so no test here
// drives them: "Submitting for review" and the one inside the video loop. The
// screen's own reaction to the switch clears the fields the first is decided
// by (status, visibility, instructions) and empties the list the second walks.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; one request
// of the save is held); the two library lists are counting reads on every
// generation's container (AccountScope.overrides); the picker returns bytes.
// HOW TO SEE IT FAIL: create_exercise_screen.dart from
// cplus-run/mission26/impl/FOLLOW2/before/ (logs/W1N2_before.log).

final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');

class _Picker extends ImagePicker {
  @override
  Future<XFile?> pickImage({
    required ImageSource source,
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    bool requestFullMetadata = true,
  }) async =>
      XFile.fromData(Uint8List.fromList(_png), name: 'cover.png');
}

/// The coach's base page, with Create Exercise pushed as the app pushes it. A
/// router of its own per account generation.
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

bool _exercisePatch(Sent s) =>
    s.table == 'custom_exercises' && s.method == 'PATCH';

void main() {
  final server = CoachToolsServer();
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
    exerciseMediaPickerProvider.overrideWithValue(_Picker()),
  ];

  /// A's own exercise, as the edit form reads it. A library draft is
  /// submitted for review only by a content editor (never a plain coach).
  void seedExercise(String visibility, String status) {
    if (status == 'draft') {
      server.tables['user_profiles']!.first['role'] = 'content_manager';
    }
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
        'visibility': visibility,
        'content_status': status,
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

  Future<void> addImage(WidgetTester t) async {
    await t.tap(find.text('MEDIA'));
    await settleReal(t);
    await t.tap(find.text('Tap to add image'));
    await settleReal(t);
  }

  /// Save, with the first request [match] names held.
  Future<Completer<void>> saveHeld(
      WidgetTester t, bool Function(Sent) match) async {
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

  /// Every stop after the row is saved: (the step held, what the record of the
  /// stop says, the way there).
  final stops =
      <(String, String, Future<Completer<void>> Function(WidgetTester))>[
    (
      'the create',
      'Exercise details',
      (t) async {
        await open(t, edit: false);
        return saveHeld(
            t, (s) => s.table == 'custom_exercises' && s.method == 'POST');
      }
    ),
    (
      "an edit's own update",
      'Exercise media',
      (t) async {
        seedExercise('private', 'approved');
        await open(t, edit: true);
        return saveHeld(t, _exercisePatch);
      }
    ),
    (
      'the review submission',
      'Exercise media',
      (t) async {
        seedExercise('global', 'draft');
        await open(t, edit: true);
        return saveHeld(t, (s) => s.table == 'review_exercise_content');
      }
    ),
    (
      'the image upload',
      'Exercise media',
      (t) async {
        await open(t, edit: false);
        await addImage(t);
        return saveHeld(t, (s) => s.path.contains('/object/exercise-media/'));
      }
    ),
    (
      'attaching the image',
      'Exercise videos',
      (t) async {
        await open(t, edit: false);
        await addImage(t);
        return saveHeld(
            t, (s) => _exercisePatch(s) && s.body.contains('image_url'));
      }
    ),
    (
      'attaching the videos',
      'Exercise muscles and equipment',
      (t) async {
        seedExercise('private', 'approved');
        await open(t, edit: true);
        return saveHeld(
            t, (s) => _exercisePatch(s) && s.body.contains('video_variants'));
      }
    ),
  ];

  bool stopped(String what) => reported.any((f) =>
      f.origin == 'CreateExerciseScreen._save' &&
      '${f.error}'.contains('$what: the signed-in account changed'));

  /// The held step lands, and the save reaches its stop.
  Future<void> land(WidgetTester t, Completer<void> hold, String what) async {
    hold.complete();
    await pumpUntil(t, () => stopped(what),
        what: 'the stop before "$what"',
        step: const Duration(milliseconds: 50));
    await settleReal(t);
  }

  for (final (step, what, toHeld) in stops) {
    testWidgets(
        'THE defect: A -> B -> A while $step is out, then it lands: the save '
        "stops before \"$what\" and A's NEW library lists are read again",
        (t) async {
      final hold = await toHeld(t);
      await switchTo(t, memberB);
      await switchTo(t, memberA);
      expect(find.text('open create'), findsOneWidget,
          reason: "premise: A's new generation, at its base page");
      final before = bothLists();
      final writes = server.writes.length;
      await land(t, hold, what);
      expect(bothLists(), [before[0] + 1, before[1] + 1],
          reason: 'W1-N2: the save stopped before any refresh');
      expect(server.writes.length, writes,
          reason: 'the remaining steps are still not made');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: A -> B while $step is out, then it lands: nothing is read '
        'again, for B or as A', (t) async {
      final hold = await toHeld(t);
      await switchTo(t, memberB);
      await settleReal(t);
      final before = bothLists();
      final asA = server.log.where((s) => s.who == memberA).length;
      final asB = server.log.where((s) => s.who == memberB).length;
      await land(t, hold, what);
      expect(bothLists(), before);
      expect(server.log.where((s) => s.who == memberA).length, asA,
          reason: 'nothing more is sent as A');
      expect(server.log.where((s) => s.who == memberB).length, asB,
          reason: 'nothing is sent for B either');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  }

  // M26 · FOLLOW3 · REVIEW_FOLLOW2 F3: the row's own write answering as a
  // failure (it was made, the answer lost) left without reading anything, so
  // A's new lists kept what they had read before it.
  // HOW TO SEE IT FAIL: create_exercise_screen.dart from
  // cplus-run/mission26/impl/FOLLOW3/before/ (logs/F2F3_before.log).
  final lost =
      <(String, String, Future<Completer<void>> Function(WidgetTester))>[
    (
      'the create',
      'createExercise',
      (t) async {
        await open(t, edit: false);
        bool match(Sent s) =>
            s.table == 'custom_exercises' && s.method == 'POST';
        server.failing = match;
        return saveHeld(t, match);
      }
    ),
    (
      "an edit's own update",
      'updateExercise',
      (t) async {
        seedExercise('private', 'approved');
        await open(t, edit: true);
        server.failing = _exercisePatch;
        return saveHeld(t, _exercisePatch);
      }
    ),
  ];

  /// The write's answer arrives, and its failure has been recorded.
  Future<void> answered(
      WidgetTester t, Completer<void> hold, String method) async {
    hold.complete();
    await pumpUntil(t, () => reported.any((f) => f.origin.endsWith('.$method')),
        what: 'the failed $method', step: const Duration(milliseconds: 50));
    await settleReal(t);
  }

  for (final (step, method, toHeld) in lost) {
    testWidgets(
        'THE defect: A -> B -> A while $step is out, then its answer is lost: '
        "A's NEW library lists are read again", (t) async {
      final hold = await toHeld(t);
      await switchTo(t, memberB);
      await switchTo(t, memberA);
      expect(find.text('open create'), findsOneWidget,
          reason: "premise: A's new generation, at its base page");
      final before = bothLists();
      final writes = server.writes.length;
      await answered(t, hold, method);
      expect(bothLists(), [before[0] + 1, before[1] + 1],
          reason: 'F3: this exit read nothing');
      expect(server.writes.length, writes,
          reason: 'the remaining steps are still not made');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: A -> B while $step is out, then its answer is lost: nothing '
        'is read again', (t) async {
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
