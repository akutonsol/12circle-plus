import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach_notes/presentation/coach_notes_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · FIXR5 · R3 (REVIEW_FIXR4): a note saved while a delete is out
// left the failed delete to keep the drawn list through a failed read: the list
// from before the new note, with no "Could not load notes".
//
// MOCKED: support/coach_tools_server.dart (real auth; a request can be held or
// failed).
// HOW TO SEE IT FAIL: coach_notes_sheet.dart from
// cplus-run/mission26/impl/FIXR5/before/ (logs/FF_all.log).

const _client = 'client-1';
const _body = 'Watch left knee';

class _App extends StatelessWidget {
  const _App();

  @override
  Widget build(BuildContext context) => MaterialApp(
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) => TextButton(
              onPressed: () =>
                  showCoachNotesSheet(context, ref, _client, 'Alma Stone'),
              child: const Text('open notes'),
            ),
          ),
        ),
      );
}

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  Map<String, Object?> row(String id, String body, String day) => {
        'id': id,
        'coach_id': memberA,
        'client_id': _client,
        'body': body,
        'tag': 'general',
        'created_at': '2026-11-${day}T00:00:00Z',
      };

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['coach_notes'] = [row('n1', _body, '01')];
    server.tables['user_profiles'] = [
      {'id': memberA, 'role': 'coach'}
    ];
  });
  tearDown(resetFailureSink);

  bool isDelete(Sent s) => s.table == 'coach_notes' && s.method == 'DELETE';
  bool isRead(Sent s) => s.table == 'coach_notes' && s.method == 'GET';
  bool isAdd(Sent s) => s.table == 'coach_notes' && s.method == 'POST';
  int reads() => server.log.where(isRead).length;
  int recorded() =>
      reported.where((f) => f.origin == 'CoachNotesSheet.delete').length;

  final note = find.text(_body);
  const couldNotLoad = 'Could not load notes';

  Future<void> open(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(600, 1200);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(const AccountScope(child: _App()));
    await settleReal(t);
    await t.tap(find.text('open notes'));
    await pumpUntil(t, () => note.evaluate().isNotEmpty,
        what: 'the note', step: const Duration(milliseconds: 50));
    await settleReal(t);
  }

  Completer<void> hold(bool Function(Sent) match) {
    final c = server.hold(match);
    addTearDown(() {
      if (!c.isCompleted) c.complete();
    });
    return c;
  }

  /// The delete of the drawn note, held; it will answer a failure.
  Future<Completer<void>> deleteOut(WidgetTester t) async {
    server.failing = isDelete;
    final out = hold(isDelete);
    await t.tap(find.byIcon(Icons.close));
    await pumpUntil(t, () => server.log.any(isDelete), what: 'the delete');
    await t.pump();
    return out;
  }

  Future<void> add(WidgetTester t) async {
    final before = reads();
    await t.enterText(find.byType(TextField), 'New note');
    await t.tap(find.byIcon(Icons.send));
    await pumpUntil(t, () => server.log.any(isAdd) && reads() > before,
        what: 'the save and the read after it');
    await settleReal(t, rounds: 14);
  }

  Future<void> answerDelete(WidgetTester t, Completer<void> out) async {
    final before = reads();
    out.complete();
    await pumpUntil(t, () => recorded() == 1 && reads() > before,
        what: 'the failed delete and its read');
    await settleReal(t, rounds: 10);
  }

  void expectSaidNotHidden() {
    expect(find.text(couldNotLoad), findsOneWidget,
        reason: 'THE defect (R3): the list without the new note was drawn as '
            'the whole list');
    expect(note, findsNothing);
  }

  Future<void> close(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await unmountAll(t);
  }

  testWidgets(
      'THE defect: a note saved while a delete is out, the delete fails and no '
      'read succeeds: not drawn without the new note', (t) async {
    await open(t);
    final out = await deleteOut(t);
    server.failing = (s) => isDelete(s) || isRead(s);
    await add(t);
    expect(find.text(couldNotLoad), findsOneWidget, reason: 'premise');
    await answerDelete(t, out);
    expectSaidNotHidden();
    await close(t);
  });

  testWidgets(
      'THE defect: the read after the save still out when the delete fails, '
      'and no read succeeds', (t) async {
    await open(t);
    final out = await deleteOut(t);
    final saveRead = hold(isRead);
    server.failing = (s) => isDelete(s) || isRead(s);
    await add(t);
    await answerDelete(t, out);
    saveRead.complete();
    await settleReal(t, rounds: 10);
    expectSaidNotHidden();
    await close(t);
  });

  testWidgets(
      'THE defect: a note saved, then a delete pressed while its read is still '
      'out; both fail', (t) async {
    await open(t);
    final saveRead = hold(isRead);
    server.failing = isRead;
    await add(t);
    expect(note, findsOneWidget, reason: 'premise: still the old list');
    final out = await deleteOut(t);
    server.failing = (s) => isDelete(s) || isRead(s);
    await answerDelete(t, out);
    saveRead.complete();
    await settleReal(t, rounds: 10);
    expectSaidNotHidden();
    await close(t);
  });

  testWidgets(
      'control: the new note was read before the delete failed: that list '
      'stays drawn through a failed read', (t) async {
    await open(t);
    final out = await deleteOut(t);
    server.tables['coach_notes'] = [
      row('n2', 'Second note', '02'),
      row('n1', _body, '01'),
    ];
    await add(t);
    expect(find.text('Second note'), findsOneWidget, reason: 'premise');
    server.failing = (s) => isDelete(s) || isRead(s);
    await answerDelete(t, out);
    expect(find.text(couldNotLoad), findsNothing);
    expect(find.text('Second note'), findsOneWidget);
    expect(note, findsOneWidget);
    await close(t);
  });
}
