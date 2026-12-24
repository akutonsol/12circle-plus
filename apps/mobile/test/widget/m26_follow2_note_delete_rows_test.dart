import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach_notes/data/coach_note_service.dart';
import 'package:circle_fitness/features/coach_notes/presentation/coach_notes_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · FOLLOW2 · W1-R-1 (REVIEW_W1, "same class nearby"): deleting a
// private coach note did not ask which row it removed. A DELETE that removed
// none (the policy filtered it, or the note was already gone) answers 204
// like one that removed it, and was taken as done: the list was read again,
// the note stayed, and nothing was said or recorded. Signed out, the call
// returned as if it had deleted.
//
// The delete now asks for the row. None (or nobody signed in) is an error, so
// it takes the path a failed delete already takes: recorded as
// `CoachNotesSheet.delete`, and "Couldn't delete the note — try again."
//
// MOCKED: support/coach_tools_server.dart (real auth; `zeroRows` answers as
// PostgREST does when no row matched).
// HOW TO SEE IT FAIL: coach_note_service.dart from
// cplus-run/mission26/impl/FOLLOW2/before/ (logs/W1R1_before.log).

const _couldnt = "Couldn't delete the note — try again.";

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['coach_notes'] = [
      {
        'id': 'n1',
        'coach_id': memberA,
        'client_id': 'client-1',
        'body': 'Watch left knee',
        'tag': 'injury',
        'created_at': '2026-11-01T00:00:00Z',
      }
    ];
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  Iterable<Sent> deletes() => server.log.where((s) => s.method == 'DELETE');
  int reads() => server.log
      .where((s) => s.method == 'GET' && s.table == 'coach_notes')
      .length;

  Future<void> openAndDelete(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(600, 1200);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) => TextButton(
              onPressed: () =>
                  showCoachNotesSheet(context, ref, 'client-1', 'Alma Stone'),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await t.tap(find.text('open'));
    await pumpUntil(t, () => find.text('Watch left knee').evaluate().isNotEmpty,
        what: 'the note', step: const Duration(milliseconds: 50));
    await t.tap(find.byIcon(Icons.close));
    await pumpUntil(t, () => deletes().isNotEmpty, what: 'the delete');
    await settleReal(t, rounds: 10);
  }

  testWidgets(
      'THE defect: a delete that removed no row is recorded and said; the '
      'note stays', (t) async {
    server.zeroRows = (s) => s.method == 'DELETE';
    await openAndDelete(t);
    expect(reported.map((f) => f.origin), ['CoachNotesSheet.delete'],
        reason: 'THE defect (W1-R-1): nothing was recorded');
    expect(reported.single.error, isA<StateError>());
    expect(find.text(_couldnt), findsOneWidget,
        reason: 'THE defect (W1-R-1): a delete that did nothing said nothing');
    expect(find.text('Watch left knee'), findsOneWidget);
    expect(t.takeException(), isNull);
    await unmountAll(t);
  });

  testWidgets(
      'control: a delete that removed the row: nothing said, the notes read '
      'again', (t) async {
    await openAndDelete(t);
    expect(reads(), 2, reason: 'the list is read again, as before');
    expect(reported, isEmpty);
    expect(find.byType(SnackBar), findsNothing);
    await unmountAll(t);
  });

  testWidgets(
      'THE defect: the delete asks for the row it removes, by note '
      'and coach', (t) async {
    await openAndDelete(t);
    final sent = deletes().single;
    expect(sent.query, contains('id=eq.n1'));
    expect(sent.query, contains('coach_id=eq.$memberA'));
    expect(sent.query, contains('select=id'),
        reason: 'without the row, none and one answer the same');
    await unmountAll(t);
  });

  test('THE defect: signed out, a delete is an error and nothing is sent',
      () async {
    await signOut();
    await expectLater(
        CoachNoteService().deleteNote('n1'), throwsA(isA<StateError>()),
        reason: 'THE defect (W1-R-1): it returned as if it had deleted');
    expect(deletes(), isEmpty);
  });
}
