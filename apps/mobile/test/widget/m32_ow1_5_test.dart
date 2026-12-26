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
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · OW-1 · #5 (team/sweep_sec.out finding 5): Create Exercise's
// media binding right after an upload had no account check.
//
// `stoppedAfterSave` guards each step of the save except the
// `bind-exercise-media` calls that follow `uploadImage` (:1025) and each
// `uploadVideo` (:1044) directly. Coach A adds media to a platform exercise
// (a media-only edit, which binds); while the upload is out B signs in. When
// the upload landed, the screen invoked `bind-exercise-media` for A's object
// with B's token. Now `stoppedAfterSave('Exercise media')` is asked before
// each bind, as before every other step: nothing is sent as B.
//
// The screen's own reaction to the switch (`_followAccount`, from its auth
// listener, which does not wait for a frame) already clears the form and its
// SnackBars in the gap; that is approved behaviour and not asserted here as
// "drawing".
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B, AccountScope;
// the upload is held); both are coaches; the exercise is another coach's, so
// A's Save is media-only and binds; the picker returns bytes. No frame is drawn
// between the switch and the answer (switchNoFrame / settleNoFrame).
// HOW TO SEE IT FAIL: create_exercise_screen.dart at 39be922 (logs
// eng_ow1_before.*).

const _exId = 'e0e00000-0000-4000-8000-000000000005';
const _otherCoach = 'c0ac0000-0000-4000-8000-00000000000c';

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

  @override
  Future<XFile?> pickVideo({
    required ImageSource source,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    Duration? maxDuration,
  }) async =>
      XFile.fromData(Uint8List.fromList([0, 0, 0, 1]), name: 'form.mp4');
}

/// The coach's base page, with Create Exercise pushed for an edit.
class _App extends StatefulWidget {
  const _App();
  @override
  State<_App> createState() => _AppState();
}

class _AppState extends State<_App> {
  late final GoRouter _router = GoRouter(routes: [
    GoRoute(
        path: '/',
        builder: (_, __) => Scaffold(body: Consumer(
            builder: (context, ref, _) => TextButton(
                onPressed: () {
                  ref.read(editingExerciseProvider.notifier).state = _exId;
                  context.push('/create');
                },
                child: const Text('open edit'))))),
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

bool _bind(Sent s) => s.table == 'bind-exercise-media';
bool _upload(Sent s, String kind) =>
    s.method == 'POST' &&
    s.path.contains('/object/exercise-media/exercises/$_exId/$kind');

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
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'coach'},
    ];
    server.tables['custom_exercises'] = [
      {
        'id': _exId,
        'coach_id': _otherCoach,
        'name': 'Goblet squat',
        'category': 'Strength',
        'muscle_group': 'Chest',
        'equipment': 'Barbell',
        'difficulty': 'Intermediate',
        'instructions': ['Stand tall'],
        'visibility': 'global',
        'content_status': 'approved',
      }
    ];
    server.answers['update_exercise_media'] = true;
  });
  tearDown(resetFailureSink);

  final overrides = <Override>[
    myExercisesProvider.overrideWith((ref) async => const <ExerciseDetail>[]),
    globalApprovedExercisesProvider
        .overrideWith((ref) async => const <ExerciseDetail>[]),
    exerciseMediaPickerProvider.overrideWithValue(_Picker()),
  ];

  Future<void> openEdit(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2600);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(AccountScope(overrides: overrides, child: const _App()));
    await settleReal(t);
    await t.tap(find.text('open edit'));
    await settleReal(t);
    await pumpUntil(t, () => find.text('Goblet squat').evaluate().isNotEmpty,
        what: 'the prefill', step: const Duration(milliseconds: 50));
    await t.tap(find.text('MEDIA'));
    await settleReal(t);
  }

  Future<void> addImage(WidgetTester t) async {
    await t.tap(find.text('Tap to add image'));
    await settleReal(t);
  }

  Future<void> addVideo(WidgetTester t) async {
    await t.tap(find.byIcon(Icons.add_circle_outline));
    await settleReal(t);
    await t.tap(find.text('Upload from device').first);
    await settleReal(t);
    expect(find.text('Video selected'), findsOneWidget, reason: 'premise');
  }

  /// Save, with A's upload of [kind] held.
  Future<Completer<void>> saveHeld(WidgetTester t, String kind) async {
    bool match(Sent s) => _upload(s, kind) && s.who == memberA;
    final hold = server.hold(match);
    addTearDown(() {
      if (!hold.isCompleted) hold.complete();
    });
    await t.tap(find.text('Save'));
    await pumpUntil(t, () => server.log.any(match), what: 'the upload is out');
    expect(server.log.where(_bind), isEmpty, reason: 'premise: not bound yet');
    return hold;
  }

  bool stoppedRecorded() => reported.any((f) =>
      f.origin == 'CreateExerciseScreen._save' &&
      '${f.error}'.contains('Exercise media: the signed-in account changed'));

  /// The upload answers; real time, NO frame, until the save reaches its
  /// stop (recorded) and the server's log is quiet.
  Future<void> landNoFrame(WidgetTester t, Completer<void> hold) async {
    hold.complete();
    for (var i = 0; i < 400 && !stoppedRecorded(); i++) {
      await settleNoFrame(t, rounds: 1);
    }
    await settleNoFrame(t, rounds: 20);
  }

  for (final (kind, label, add) in [
    ('image', 'the image', addImage),
    ('video', 'a video', addVideo),
  ]) {
    testWidgets(
        'THE defect ($label): B signs in while the upload is out: when it '
        'lands, bind-exercise-media is not invoked as B (or anyone), and the '
        'stop is recorded', (t) async {
      await openEdit(t);
      await add(t);
      final hold = await saveHeld(t, kind);
      final writesOfB = server.writesBy(memberB).length;
      await switchNoFrame(t, memberB);
      expect(Supabase.instance.client.auth.currentUser?.id, memberB,
          reason: 'premise: B is signed in');
      await landNoFrame(t, hold);
      expect(server.log.where((s) => _bind(s) && s.who == memberB), isEmpty,
          reason: "THE defect: A's object was bound with B's token");
      expect(server.log.where(_bind), isEmpty, reason: 'nor as anyone else');
      expect(server.writesBy(memberB).length, writesOfB,
          reason: 'nothing at all is written as B');
      expect(stoppedRecorded(), isTrue, reason: 'the stop is recorded');
      await settleReal(t);
      expect(find.byType(SnackBar), findsNothing);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control ($label): no switch: the upload is bound as A once and the '
        'media saved as A (so the zero above is the owner check)', (t) async {
      await openEdit(t);
      await add(t);
      final hold = await saveHeld(t, kind);
      hold.complete();
      await pumpUntil(
          t,
          () => server.log
              .any((s) => s.table == 'update_exercise_media'),
          what: 'the media RPC',
          step: const Duration(milliseconds: 50));
      expect(server.log.where((s) => _bind(s) && s.who == memberA).length, 1,
          reason: 'its own bind');
      expect(server.log.where((s) => s.who == memberB), isEmpty);
      expect(stoppedRecorded(), isFalse);
      await settleReal(t);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  }
}
