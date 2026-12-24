import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/create_exercise_screen.dart';
import 'package:circle_fitness/features/exercise_database/presentation/widgets/coach_focus_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 25 · W4 · I4A-10 (REVIEW_I4_ASYNC), exercise part: dialog and sheet
// TextEditingControllers that were never disposed, one leaked per opening
// (non-admin residuals of H-14):
// - Create Exercise, "Import JSON": the paste field's controller;
// - Coach Focus, the coaching editor sheet: the focus, note and video fields,
//   and the cue-pack name (kept across the pack dialogs while the sheet is
//   open, so a failed pack save keeps the name typed).
//
// Each is now disposed with its own route's subtree (`AdminDialogControllers`,
// the H-14 helper, as W3 did for the dashboard and the client page): after the
// closing animation, when no field listens any more. NOT when showDialog /
// showModalBottomSheet returns, which is the START of that animation (the
// field is still drawn), and the Import still reads the text it was given.
// Nothing visible changes.
//
// MOCKED: a signed-in Supabase (support/row_checking_postgrest.dart).
// HOW TO SEE IT FAIL: create_exercise_screen.dart and coach_focus_section.dart
// from cplus-run/mission25/impl/W4/before/ (logs/I4A-10_before.log).

const _uid = '00000000-0000-4000-8000-0000000a4a10';

void _noop() {}

/// True once [c] has been disposed (ChangeNotifier asserts on use after).
bool _disposed(TextEditingController c) {
  try {
    c.addListener(_noop);
    c.removeListener(_noop);
    return false;
  } on FlutterError {
    return true;
  }
}

class _Svc extends CustomExerciseService {
  @override
  Future<List<ExerciseDetail>> getMyExercises() async => const [];
}

void main() {
  final server = RowCheckingPostgrest(_uid);
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  void bigView(WidgetTester t) {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2600);
    addTearDown(t.view.reset);
  }

  List<Override> overrides() => [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
      ];

  TextEditingController controllerOf(WidgetTester t, Finder field) =>
      t.widget<TextField>(field).controller!;

  group('Create Exercise · Import JSON', () {
    Future<TextEditingController> openImport(WidgetTester t) async {
      bigView(t);
      await t.pumpWidget(ProviderScope(
        overrides: [
          ...overrides(),
          customExerciseSvcProvider.overrideWithValue(_Svc()),
          editingExerciseProvider.overrideWith((ref) => null),
        ],
        child: const MaterialApp(home: CreateExerciseScreen()),
      ));
      await t.pumpAndSettle();
      await t.tap(find.text('Import JSON'));
      await t.pumpAndSettle();
      expect(find.text('Paste exercise JSON'), findsOneWidget,
          reason: 'premise');
      return controllerOf(
          t,
          find.descendant(
              of: find.byType(AlertDialog), matching: find.byType(TextField)));
    }

    testWidgets(
        'Cancel: the paste field\'s controller is disposed after the '
        'closing animation, not before', (t) async {
      final c = await openImport(t);
      expect(_disposed(c), isFalse, reason: 'premise: in use');
      await t.tap(find.text('Cancel'));
      await t.pump();
      expect(find.byType(AlertDialog), findsOneWidget,
          reason: 'premise: the dialog is still closing');
      expect(_disposed(c), isFalse,
          reason: 'the field is still drawn during the closing animation');
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(_disposed(c), isTrue,
          reason: 'THE defect: the dialog\'s controller was never disposed');
    });

    testWidgets(
        'Import: the text pasted is still applied, then the '
        'controller is disposed', (t) async {
      final c = await openImport(t);
      await t.enterText(
          find.descendant(
              of: find.byType(AlertDialog), matching: find.byType(TextField)),
          '{"exercise_name": "Heel-Raised Squat"}');
      await t.tap(find.text('Import'));
      await t.pumpAndSettle();
      expect(find.text('Imported — review the fields, add a video, and save.'),
          findsOneWidget);
      await t.tap(find.text('BASICS'));
      await t.pumpAndSettle();
      expect(find.widgetWithText(TextFormField, 'Heel-Raised Squat'),
          findsOneWidget,
          reason: 'the import read the text it was given');
      expect(_disposed(c), isTrue);
      expect(reported, isEmpty);
    });
  });

  group('Coach Focus · the coaching editor', () {
    Future<void> openEditor(WidgetTester t) async {
      // The coach's own overlay on this exercise: the section offers Edit.
      server.reads['coach_exercise_media'] = {
        'coach_id': _uid,
        'exercise_id': 'ex-1',
        'focus': ['Brace hard'],
        'note': 'Slow down',
      };
      bigView(t);
      await t.pumpWidget(ProviderScope(
        overrides: overrides(),
        child: const MaterialApp(
            home: Scaffold(
                body: SingleChildScrollView(
                    child: CoachFocusSection(exerciseId: 'ex-1')))),
      ));
      await t.pumpAndSettle();
      await t.tap(find.text('Edit'));
      await t.pumpAndSettle();
      expect(find.text('Coach this exercise'), findsOneWidget,
          reason: 'premise: the sheet is open');
    }

    List<TextEditingController> sheetFields(WidgetTester t) => [
          for (final w in t.widgetList<TextField>(find.descendant(
              of: find.byType(BottomSheet), matching: find.byType(TextField))))
            w.controller!
        ];

    Future<void> closeSheet(WidgetTester t) async {
      Navigator.of(t.element(find.text('Coach this exercise'))).pop();
      await t.pump();
    }

    testWidgets(
        'the focus, note and video controllers are disposed after '
        'the sheet\'s closing animation, not before', (t) async {
      await openEditor(t);
      final fields = sheetFields(t);
      expect(fields, hasLength(3), reason: 'premise: focus, note, video');
      await closeSheet(t);
      expect(find.text('Coach this exercise'), findsOneWidget,
          reason: 'premise: the sheet is still closing');
      expect(fields.where(_disposed), isEmpty,
          reason: 'the fields are still drawn during the closing animation');
      await t.pumpAndSettle();
      expect(find.text('Coach this exercise'), findsNothing);
      expect(fields.map(_disposed), [true, true, true],
          reason: 'THE defect: the sheet\'s controllers were never disposed');
    });

    testWidgets(
        'the cue-pack name is kept across its dialog while the sheet '
        'is open, and disposed with the sheet', (t) async {
      await openEditor(t);
      expect(sheetFields(t).first.text, 'Brace hard',
          reason: 'premise: the cues to save as a pack');
      await t.ensureVisible(find.text('＋ Save these as a pack'));
      await t.pumpAndSettle();
      await t.tap(find.text('＋ Save these as a pack'));
      await t.pumpAndSettle();
      final name = controllerOf(
          t,
          find.descendant(
              of: find.byType(AlertDialog), matching: find.byType(TextField)));
      await t.enterText(
          find.descendant(
              of: find.byType(AlertDialog), matching: find.byType(TextField)),
          'Squat cues');
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing, reason: 'premise');
      expect(_disposed(name), isFalse,
          reason: 'the sheet is open: the name is kept for the next try');
      expect(name.text, 'Squat cues');
      await closeSheet(t);
      await t.pumpAndSettle();
      expect(_disposed(name), isTrue,
          reason: 'THE defect: the pack name\'s controller was never '
              'disposed');
    });
  });
}
