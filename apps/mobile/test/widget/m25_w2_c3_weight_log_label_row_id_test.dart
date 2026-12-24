import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// Mission 25 · W2 · COMBINED-C-3, the progress_screen.dart part
// (REVIEW_M24_COMBINED Findings C-3).
//
// A weigh-in whose `weight_kg` is not a finite number is left out of Body
// Progress and recorded (M24 · M23-NF-04), but the record named only
// `weight_logs.weight_kg` — not WHICH weigh-in, so it could not be found. It
// now carries the row id, as the M22 label convention does
// (`table.column <row id>`; the read is `select()`, so `id` is already
// there: no request changes).
//
// The `user_profiles.*` labels on this screen are NOT given the member's id
// (PD-A24: whether a record may carry a user id is the owner's). Pinned
// below, so a later change to them is a decision, not a drift.
//
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission25/impl/W2/before/.

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  String ago(int days) => DateTime.now()
      .toUtc()
      .subtract(Duration(days: days, hours: 1))
      .toIso8601String();

  Future<void> open(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 2600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ProgressScreen())));
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  List<String> records() => [for (final f in reported) '${f.error}'];

  testWidgets('THE defect: the unreadable weigh-in is recorded WITH its row id',
      (t) async {
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'weight_kg': 80.0, 'weight_goal_kg': 75.0}
        ],
      },
      'weight_logs': {
        memberA: [
          {'id': 'w-bad', 'weight_kg': 'NaN', 'logged_at': ago(1)},
          {'id': 'w-ok', 'weight_kg': 79.5, 'logged_at': ago(2)},
        ],
      },
      'body_measurements': {memberA: []},
    });
    await open(t);
    expect(find.text('79.5 kg'), findsWidgets,
        reason: 'premise: the readable weigh-in is drawn');
    expect(records(),
        ['Bad state: weight_logs.weight_kg w-bad is not a finite number: NaN'],
        reason: 'THE defect: "weight_logs.weight_kg is not a finite number" — '
            'no row');
    await close(t);
  });

  testWidgets(
      'PIN (PD-A24): a user_profiles label is NOT given the member\'s id',
      (t) async {
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'weight_kg': 'NaN', 'weight_goal_kg': 75.0}
        ],
      },
      'weight_logs': {memberA: []},
      'body_measurements': {memberA: []},
    });
    await open(t);
    expect(records(), isNotEmpty, reason: 'premise: the NaN was read');
    expect(records().toSet(),
        {'Bad state: user_profiles.weight_kg is not a finite number: NaN'});
    expect(records().where((r) => r.contains(memberA)), isEmpty);
    await close(t);
  });
}
