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

// Mission 26 · FOLLOW3 · REVIEW_FOLLOW2 F1: since FOLLOW2 a delete that removed
// no row is a failure, and the sheet returned from that failure without reading
// the list again. So
//  * a second tap on a cross whose delete was out removed no row, and the coach
//    was told "Couldn't delete the note" although it was deleted;
//  * a note already deleted elsewhere stayed drawn and failed at every tap.
//
// The list is now read again on the failure path too (the notes already drawn
// stay if that read fails as well), and a note whose delete is out, or done and
// still drawn, is not sent again. No wording changed.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; a request can
// be held, failed or answered as PostgREST does when no row matched).
// HOW TO SEE IT FAIL: coach_notes_sheet.dart from
// cplus-run/mission26/impl/FOLLOW3/before/ (logs/I4_before.log).

const _client = 'client-1';
const _couldnt = "Couldn't delete the note — try again.";
const _body = 'Watch left knee';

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
      for (final u in [memberA, memberB]) {'id': u, 'role': 'coach'},
    ];
  });
  tearDown(resetFailureSink);

  bool isDelete(Sent s) => s.table == 'coach_notes' && s.method == 'DELETE';
  bool isRead(Sent s) => s.table == 'coach_notes' && s.method == 'GET';
  int deletes() => server.log.where(isDelete).length;
  int reads() => server.log.where(isRead).length;
  bool failureRecorded() =>
      reported.any((f) => f.origin == 'CoachNotesSheet.delete');

  final note = find.text(_body);
  final cross = find.byIcon(Icons.close);
  final none = find.text('No notes yet. Add your first below.');

  Future<void> openNotes(WidgetTester t) async {
    await t.tap(find.text('open notes'));
    await pumpUntil(t, () => note.evaluate().isNotEmpty,
        what: 'the note', step: const Duration(milliseconds: 50));
    // The sheet has finished sliding in.
    await settleReal(t);
  }

  Future<void> mount(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(600, 1200);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(const AccountScope(child: _App()));
    await settleReal(t);
  }

  Completer<void> hold(bool Function(Sent) match) {
    final c = server.hold(match);
    addTearDown(() {
      if (!c.isCompleted) c.complete();
    });
    return c;
  }

  /// As the server answers: the first delete removes the row, a later one finds
  /// none.
  void onlyTheFirstDeleteFindsTheRow() =>
      server.zeroRows = (s) => isDelete(s) && deletes() > 1;

  testWidgets(
      'THE defect: a second tap while the delete is out is not sent, and no '
      'failure is said of a note that was deleted', (t) async {
    await mount(t);
    await openNotes(t);
    onlyTheFirstDeleteFindsTheRow();
    final held = hold(isDelete);
    await t.tap(cross);
    await pumpUntil(t, () => deletes() == 1, what: 'the delete is out');
    await t.tap(cross);
    await settleReal(t);
    server.tables['coach_notes'] = [];
    held.complete();
    await pumpUntil(t, () => none.evaluate().isNotEmpty,
        what: 'the list read again');
    await settleReal(t, rounds: 10);
    expect(deletes(), 1, reason: 'THE defect (F1): the delete was sent twice');
    expect(find.text(_couldnt), findsNothing);
    expect(reported, isEmpty);
    expect(t.takeException(), isNull);
    await unmountAll(t);
  });

  testWidgets(
      'THE defect: a tap on the deleted note, still drawn while the list is '
      'read again, is not sent', (t) async {
    await mount(t);
    await openNotes(t);
    onlyTheFirstDeleteFindsTheRow();
    final again = hold(isRead);
    await t.tap(cross);
    await pumpUntil(t, () => reads() == 2,
        what: 'the list is being read again');
    expect(note, findsOneWidget, reason: 'premise: still drawn');
    await t.tap(cross);
    await settleReal(t);
    server.tables['coach_notes'] = [];
    again.complete();
    await settleReal(t, rounds: 10);
    expect(deletes(), 1, reason: 'THE defect (F1): the delete was sent twice');
    expect(find.text(_couldnt), findsNothing);
    expect(reported, isEmpty);
    await unmountAll(t);
  });

  testWidgets(
      'THE defect: a note already deleted elsewhere is said once and leaves '
      'the list', (t) async {
    await mount(t);
    await openNotes(t);
    server.tables['coach_notes'] = [];
    server.zeroRows = isDelete;
    await t.tap(cross);
    await pumpUntil(t, failureRecorded, what: 'the failed delete');
    await settleReal(t, rounds: 10);
    expect(note, findsNothing,
        reason: 'THE defect (F1): the list was not read again');
    expect(none, findsOneWidget);
    expect(find.text(_couldnt), findsOneWidget, reason: 'the existing message');
    expect(reads(), 2);
    await unmountAll(t);
  });

  testWidgets(
      'control: the delete and the read after it both fail: said, and the '
      'notes drawn stay', (t) async {
    await mount(t);
    await openNotes(t);
    server.failing = (s) => s.table == 'coach_notes';
    await t.tap(cross);
    await pumpUntil(t, failureRecorded, what: 'the failed delete');
    await settleReal(t, rounds: 10);
    expect(find.text(_couldnt), findsOneWidget);
    expect(note, findsOneWidget);
    expect(find.text('Could not load notes'), findsNothing);
    await unmountAll(t);
  });

  testWidgets('control: a delete that failed can be tapped again', (t) async {
    await mount(t);
    await openNotes(t);
    server.failing = isDelete;
    await t.tap(cross);
    await pumpUntil(t, failureRecorded, what: 'the failed delete');
    await settleReal(t, rounds: 10);
    expect(note, findsOneWidget, reason: 'premise: the server still holds it');
    server.failing = (_) => false;
    server.tables['coach_notes'] = [];
    await t.tap(cross);
    await pumpUntil(t, () => none.evaluate().isNotEmpty,
        what: 'the second delete');
    expect(deletes(), 2);
    await unmountAll(t);
  });

  /// A's delete is out and will answer as a failure (the row removed, the
  /// answer lost).
  Future<Completer<void>> deleteHeldAnswerLost(WidgetTester t) async {
    await mount(t);
    await openNotes(t);
    server.failing = isDelete;
    final held = hold(isDelete);
    await t.tap(cross);
    await pumpUntil(t, () => deletes() == 1, what: 'the delete is out');
    expect(server.log.where(isDelete).single.who, memberA, reason: 'premise');
    return held;
  }

  testWidgets(
      'A -> B -> A while a delete is out whose answer is then lost: the notes '
      'A reopened are read again', (t) async {
    final held = await deleteHeldAnswerLost(t);
    await switchTo(t, memberB);
    await switchTo(t, memberA);
    await openNotes(t);
    final before = reads();
    server.tables['coach_notes'] = [];
    held.complete();
    await pumpUntil(t, failureRecorded, what: 'the failed delete');
    await settleReal(t, rounds: 10);
    expect(reads(), before + 1,
        reason: 'THE defect (F1): the failure path read nothing');
    expect(note, findsNothing);
    expect(none, findsOneWidget);
    expect(find.text(_couldnt), findsNothing,
        reason: 'the sheet that asked is gone');
    await unmountAll(t);
  });

  testWidgets('control: A -> B while it is out: nothing is read, for B or as A',
      (t) async {
    final held = await deleteHeldAnswerLost(t);
    await switchTo(t, memberB);
    final before = reads();
    held.complete();
    await pumpUntil(t, failureRecorded, what: 'the failed delete');
    await settleReal(t, rounds: 10);
    expect(reads(), before);
    expect(find.text(_couldnt), findsNothing);
    expect(t.takeException(), isNull);
    await unmountAll(t);
  });
}

/// A coach's page with the notes action; AccountScope builds it again for each
/// account generation.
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
