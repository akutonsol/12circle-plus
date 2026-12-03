// E4 (scoring integrity, 2026-12-03): the pieces the meal and booking awards
// are built from. See award_refs_are_row_ids_test.dart for the why.
import 'package:circle_fitness/core/data/row_id.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/scoring/data/score_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

final _v4 = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  Map<String, dynamic> award(String action) => server
      .writes('award_points')
      .map((w) => w.row)
      .singleWhere((r) => r['p_action'] == action);

  test('a booking award names the call, and stays keyed on its slot', () async {
    await ScoreEngine(forUid: memberA)
        .bookSession('call-1', slotId: 'slot-1');
    final a = award('book_session');
    expect((a['p_ref_type'], a['p_ref_id'], a['p_dedup_key']),
        ('call', 'call-1', 'book:slot-1'),
        reason: 'the reference is the call (E4); the key is the slot, as the '
            'shipped app keyed it, so a cancel + re-book scores once');
  });

  test('newRowId: version-4 UUIDs, not repeated', () {
    final ids = {for (var i = 0; i < 2000; i++) newRowId()};
    expect(ids, hasLength(2000));
    expect(ids.every(_v4.hasMatch), isTrue);
  });
}
