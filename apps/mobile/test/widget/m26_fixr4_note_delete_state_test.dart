import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach_notes/presentation/coach_notes_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · FIXR4:
//  * R4A-5 (REVIEW_FOLLOW3 F6): after a failed note delete the drawn notes are
//    kept through a failed read, and stayed kept: a note saved later, whose
//    read failed, was missing with nothing said.
//  * R4X-3: while a delete is out, or done and still drawn, a second press does
//    nothing, and "Delete note" still said it was an enabled button.
//
// MOCKED: support/coach_tools_server.dart (real auth; a request can be held or
// failed).
// HOW TO SEE IT FAIL: coach_notes_sheet.dart from
// cplus-run/mission26/impl/FIXR4/before/ (logs/FF_all.log).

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

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['coach_notes'] = [
      {
        'id': 'n1',
        'coach_id': memberA,
        'client_id': _client,
        'body': _body,
        'tag': 'injury',
        'created_at': '2026-11-01T00:00:00Z',
      }
    ];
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
  final cross = find.byIcon(Icons.close);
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

  Future<void> failedDelete(WidgetTester t) async {
    server.failing = isDelete;
    await t.tap(cross);
    await pumpUntil(t, () => recorded() == 1 && reads() == 2,
        what: 'the failed delete and its read');
    await settleReal(t, rounds: 10);
    server.failing = (_) => false;
  }

  Future<void> add(WidgetTester t) async {
    await t.enterText(find.byType(TextField), 'New note');
    await t.tap(find.byIcon(Icons.send));
    await pumpUntil(t, () => server.log.any(isAdd), what: 'the save');
    await settleReal(t, rounds: 14);
  }

  testWidgets(
      'THE defect: after a failed delete, a note saved whose read fails is '
      'not hidden behind the old list', (t) async {
    await open(t);
    await failedDelete(t);
    expect(note, findsOneWidget, reason: 'premise');
    server.failing = isRead;
    await add(t);
    expect(find.text(couldNotLoad), findsOneWidget,
        reason: 'THE defect (R4A-5): the list without the new note was drawn '
            'as the whole list');
    expect(t.takeException(), isNull);
    await unmountAll(t);
  });

  testWidgets('control: after a failed delete, a note saved and read is drawn',
      (t) async {
    await open(t);
    await failedDelete(t);
    server.tables['coach_notes'] = [
      ...server.tables['coach_notes']!,
      {
        'id': 'n2',
        'coach_id': memberA,
        'client_id': _client,
        'body': 'Second note',
        'tag': 'general',
        'created_at': '2026-11-02T00:00:00Z',
      }
    ];
    await add(t);
    expect(find.text('Second note'), findsOneWidget);
    expect(find.text(couldNotLoad), findsNothing);
    await unmountAll(t);
  });

  SemanticsData deleteNode(WidgetTester t) =>
      t.getSemantics(find.bySemanticsLabel('Delete note')).getSemanticsData();

  void expectDisabled(WidgetTester t) {
    final data = deleteNode(t);
    expect(data.flagsCollection.isButton, isTrue);
    expect(data.flagsCollection.isEnabled, Tristate.isFalse,
        reason:
            'THE defect (R4X-3): a press does nothing, and it was not said');
    expect(data.hasAction(SemanticsAction.tap), isFalse);
  }

  void expectPressable(WidgetTester t) {
    final data = deleteNode(t);
    expect(data.flagsCollection.isButton, isTrue);
    expect(data.flagsCollection.isEnabled, isNot(Tristate.isFalse));
    expect(data.hasAction(SemanticsAction.tap), isTrue);
  }

  testWidgets(
      'THE defect: "Delete note" says it is disabled while the delete is out '
      'and while the deleted note is still drawn', (t) async {
    final semantics = t.ensureSemantics();
    await open(t);
    expectPressable(t);
    final out = hold(isDelete);
    final again = hold(isRead);
    await t.tap(cross);
    await pumpUntil(t, () => server.log.any(isDelete), what: 'the delete');
    await t.pump();
    expectDisabled(t);
    server.tables['coach_notes'] = [];
    out.complete();
    await pumpUntil(t, () => reads() == 2, what: 'the list being read again');
    await t.pump();
    expect(note, findsOneWidget, reason: 'premise: still drawn');
    expectDisabled(t);
    again.complete();
    await settleReal(t, rounds: 10);
    semantics.dispose();
    await unmountAll(t);
  });

  testWidgets(
      'THE defect: disabled while out; a delete that failed can be pressed '
      'again', (t) async {
    final semantics = t.ensureSemantics();
    await open(t);
    server.failing = isDelete;
    final out = hold(isDelete);
    await t.tap(cross);
    await pumpUntil(t, () => server.log.any(isDelete), what: 'the delete');
    await t.pump();
    expectDisabled(t);
    out.complete();
    await pumpUntil(t, () => recorded() == 1, what: 'the failed delete');
    await settleReal(t, rounds: 10);
    expectPressable(t);
    semantics.dispose();
    await unmountAll(t);
  });
}
