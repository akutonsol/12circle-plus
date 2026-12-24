import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · FIX6 · M25-FIN-09 (REVIEW_FINAL_COMBINED): a fidelity fix to
// the shared fake test/support/coach_tools_server.dart.
//
// A write that asks for ONE row back (`.select().single()`, which sends
// `Accept: application/vnd.pgrst.object+json`) was answered with a row even
// when the test had made it match no row (`zeroRows`, how a test models RLS
// filtering a write out). PostgREST answers that request 406, code PGRST116
// ("JSON object requested, multiple (or no) rows returned"; details "The
// result contains 0 rows", the body the repo's other fakes use), which
// postgrest-dart raises as an error. No current test took that path; a later
// one modelling RLS as zero rows would have passed against an answer the
// server never gives.
//
// What changes: only that request (object Accept, a write, zeroRows true).
// A list write (`.select()`) still answers `[]`, and a write that matches a
// row still answers the row. MOCKED: nothing but the fake itself, behind the
// real postgrest client. HOW TO SEE IT FAIL: test/support/coach_tools_server
// .dart from cplus-run/mission25/impl/FIX6/before/ (logs/FIN09_before.log).

void main() {
  final server = CoachToolsServer();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
  });

  SupabaseQueryBuilder things() => Supabase.instance.client.from('things');

  test(
      'THE defect: a write asked for one row that matches none is 406 '
      'PGRST116, an error for .single()', () async {
    server.zeroRows = (s) => s.table == 'things';
    Object? error;
    try {
      await things().update({'name': 'x'}).eq('id', 'gone').select().single();
    } catch (e) {
      error = e;
    }
    expect(error, isA<PostgrestException>(),
        reason: 'M25-FIN-09: the fake answered the row; PostgREST answers 406');
    expect((error! as PostgrestException).code, 'PGRST116');
    expect(server.writes.single.who, memberA, reason: 'premise: one write');
  });

  test('THE defect, insert: the same 406 for an insert asked for one row',
      () async {
    server.zeroRows = (s) => s.table == 'things';
    await expectLater(
        things().insert({'name': 'x'}).select().single(),
        throwsA(isA<PostgrestException>()
            .having((e) => e.code, 'code', 'PGRST116')));
  });

  test('control: a list write that matches no row is still []', () async {
    server.zeroRows = (s) => s.table == 'things';
    final rows = await things().update({'name': 'x'}).eq('id', 'gone').select();
    expect(rows, isEmpty);
  });

  test('control: a write that matches a row still answers it, as before',
      () async {
    final row = await things()
        .update({'name': 'x'})
        .eq('id', 'row-1')
        .select()
        .single();
    expect(row['id'], 'row-1');
  });
}
