import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/widgets/coach_focus_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 25 · FIX4 · M25-A11Y-05 (item4 REVIEW_ITEM4_A11Y): W4's I4A-10
// disposes the Coach Focus sheet's controllers with the sheet (the pack name
// too). After `await createCoachingPack(...)` the code checked only that the
// coach was still signed in (`mine()`), then cleared the pack name. A coach
// who swiped the sheet away while the pack was being saved had that
// `clear()` run on a disposed controller: in a debug build an uncaught "used
// after being disposed" error, in release a no-op.
//
// Now the name is cleared only while the sheet is still mounted. With the
// sheet open it is cleared after a save, as before.
//
// Harness: m25_w4_i4a10_exercise_dialog_controllers_disposed_test's (the
// real section; a signed-in Supabase whose writes can be held,
// support/row_checking_postgrest.dart). MOCKED.
// HOW TO SEE IT FAIL: coach_focus_section.dart from
// cplus-run/mission25/impl/FIX4/before/ (logs/A11Y-05_before.log).

const _uid = '00000000-0000-4000-8000-0000000f4a05';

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

  Future<void> openEditor(WidgetTester t) async {
    server.reads['coach_exercise_media'] = {
      'coach_id': _uid,
      'exercise_id': 'ex-1',
      'focus': ['Brace hard'],
      'note': 'Slow down',
    };
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2600);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
      ],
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

  Finder dialogField() => find.descendant(
      of: find.byType(AlertDialog), matching: find.byType(TextField));

  /// Names the pack and taps Save; the pack's insert is then held.
  Future<TextEditingController> saveHeld(WidgetTester t) async {
    await t.ensureVisible(find.text('＋ Save these as a pack'));
    await t.pumpAndSettle();
    await t.tap(find.text('＋ Save these as a pack'));
    await t.pumpAndSettle();
    final name = t.widget<TextField>(dialogField()).controller!;
    await t.enterText(dialogField(), 'Squat cues');
    server.gate = Completer<void>();
    await t.tap(find.text('Save').last);
    // Not pumpAndSettle: a save in flight may draw a spinner.
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(AlertDialog), findsNothing, reason: 'premise');
    expect(server.writes.where((w) => w.contains('coach_coaching_packs')),
        hasLength(1),
        reason: 'premise: the pack is being saved');
    return name;
  }

  testWidgets(
      'THE defect: the sheet was swiped away while the pack was saved — '
      'nothing is written to its disposed pack-name controller', (t) async {
    await openEditor(t);
    final name = await saveHeld(t);
    Navigator.of(t.element(find.text('Coach this exercise'))).pop();
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Coach this exercise'), findsNothing,
        reason: 'premise: the sheet is gone');
    expect(_disposed(name), isTrue,
        reason: 'premise: its controllers went with it (I4A-10)');
    server.gate!.complete();
    await t.pump();
    await t.pumpAndSettle();
    expect(t.takeException(), isNull,
        reason: 'THE defect: clear() on the disposed controller threw');
    expect(reported, isEmpty);
  });

  testWidgets(
      'control: with the sheet open, the name is cleared after the pack is '
      'saved, as before', (t) async {
    await openEditor(t);
    final name = await saveHeld(t);
    expect(name.text, 'Squat cues', reason: 'premise: kept while it saves');
    server.gate!.complete();
    await t.pump();
    await t.pumpAndSettle();
    expect(_disposed(name), isFalse);
    expect(name.text, isEmpty, reason: 'saved: the name is cleared');
    expect(t.takeException(), isNull);
  });
}
