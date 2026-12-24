import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/package_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

// Mission 25 · W3 · I4A-10 (REVIEW_I4_ASYNC; client-page part): two dialogs
// on the coach's client page made a TextEditingController and never disposed
// it, one leaked per dialog opened (non-admin residuals of H-14):
//
//   * Coach Action Center · Edit (`_edit`, the Edit Action dialog);
//   * Custom Price (`_showCustomPriceDialog`; not in the review, same leak,
//     named by the M25 triage).
//
// Each is now disposed with the dialog's own subtree (AdminDialogControllers,
// the H-14 helper): after the closing animation, when its field no longer
// listens. NOT when showDialog returns, the START of that animation (the
// field is still drawn and would use a disposed controller).
//
// MOCKED (reads overridden; writes answered by a fake PostgREST).
// HOW TO SEE IT FAIL: client_detail_screen.dart from
// cplus-run/mission25/impl/W3/before/ (logs/I4A-10_client_detail_before.log).

const _uid = '00000000-0000-4000-8000-0000000c3a1c';
const _clientId = '00000000-0000-4000-8000-00000000c31c';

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

TextEditingController _dialogController(WidgetTester t) => t
    .widget<TextField>(find.descendant(
        of: find.byType(AlertDialog), matching: find.byType(TextField)))
    .controller!;

Finder _inDialog(String text) =>
    find.descendant(of: find.byType(AlertDialog), matching: find.text(text));

/// Closes the dialog with [button], checks the controller is NOT disposed
/// mid-way through the closing animation, then that it is once the dialog
/// has gone, with nothing having used it after.
Future<void> _closeAndCheck(
    WidgetTester t, TextEditingController c, String button) async {
  await t.tap(_inDialog(button));
  await t.pump();
  await t.pump(const Duration(milliseconds: 30));
  expect(find.byType(AlertDialog), findsOneWidget,
      reason: 'premise: mid-way through the closing animation');
  expect(_disposed(c), isFalse,
      reason: 'the field is still drawn: disposing now is too early');
  for (var i = 0; i < 10; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
  expect(find.byType(AlertDialog), findsNothing,
      reason: 'premise: the dialog has gone');
  expect(t.takeException(), isNull,
      reason: 'nothing used the controller after it was disposed');
  expect(_disposed(c), isTrue,
      reason: "THE defect: the dialog's controller leaked");
}

void main() {
  final server = RowCheckingPostgrest(_uid);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(server.reset);

  group('Custom Price dialog', () {
    Future<TextEditingController> open(WidgetTester t) async {
      t.view.physicalSize = const Size(1000, 2000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
                onPressed: () => showCustomPriceDialogForTest(context, 'c-1'),
                child: const Text('open')),
          ),
        ),
      ));
      await t.tap(find.text('open'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.text('Custom Price'), findsOneWidget, reason: 'premise');
      return _dialogController(t);
    }

    testWidgets('Cancel: disposed once the dialog has gone', (t) async {
      final c = await open(t);
      await t.enterText(find.byType(TextField), '150');
      await _closeAndCheck(t, c, 'Cancel');
    });

    testWidgets(
        'a refused entry keeps the dialog (and its controller) open; Cancel '
        'then disposes it', (t) async {
      final c = await open(t);
      await t.enterText(find.byType(TextField), 'abc');
      await t.tap(_inDialog('Save'));
      for (var i = 0; i < 4; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(AlertDialog), findsOneWidget,
          reason: 'premise: the entry was refused inside the dialog');
      expect(_disposed(c), isFalse, reason: 'still in use');
      await _closeAndCheck(t, c, 'Cancel');
    });

    testWidgets('a saved price: disposed once the dialog has gone', (t) async {
      final c = await open(t);
      await t.enterText(find.byType(TextField), '150');
      await t.tap(_inDialog('Save'));
      for (var i = 0; i < 6; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)));
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(server.writes.where((w) => w.startsWith('PATCH')), isNotEmpty,
          reason: 'premise: the price was written');
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(AlertDialog), findsNothing,
          reason: 'premise: the dialog closed after the save');
      expect(t.takeException(), isNull);
      expect(_disposed(c), isTrue,
          reason: "THE defect: the dialog's controller leaked");
    });
  });

  group('Coach Action Center · Edit Action dialog', () {
    Future<TextEditingController> open(WidgetTester t) async {
      t.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(1200, 4000);
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [
          clientDetailProvider(_clientId).overrideWith((ref) async => {
                'id': _clientId,
                'first_name': 'Jordan',
                'last_name': 'Test',
                'role': 'client',
              }),
          clientHasPaidPlanProvider(_clientId)
              .overrideWith((ref) async => true),
          clientScheduleProvider(_clientId).overrideWith((ref) async => null),
          clientScoreProvider(_clientId).overrideWith((ref) async => null),
        ],
        child: const MaterialApp(
          home: ClientDetailScreen(
              clientId: _clientId, clientName: 'Jordan', owner: _uid),
        ),
      ));
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      final edit = find.text('Edit').first;
      await t.ensureVisible(edit);
      await t.pump();
      await t.tap(edit);
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.text('Edit Action'), findsOneWidget, reason: 'premise');
      return _dialogController(t);
    }

    testWidgets('Cancel: disposed once the dialog has gone', (t) async {
      final c = await open(t);
      await _closeAndCheck(t, c, 'Cancel');
    });

    testWidgets(
        'Save: the edit is kept, and the controller disposed once '
        'the dialog has gone', (t) async {
      final c = await open(t);
      await t.enterText(
          find.descendant(
              of: find.byType(AlertDialog), matching: find.byType(TextField)),
          'Call Jordan on Friday');
      await _closeAndCheck(t, c, 'Save');
      expect(find.text('Call Jordan on Friday'), findsOneWidget,
          reason: 'the edited text was read before the controller went');
    });
  });
}
