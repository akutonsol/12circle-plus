// Mission 17 · UX-64 · Accountability pods (Community) at every phone and
// text size.
//
// Pods had no fit test. This runs the screen with a pod the member is in and
// two open pods — long names and descriptions — at 4 phones × 4 text sizes:
// no row overflows, no text is shrunk or cut.
//
// Harness: pods_failures_are_said_test's (the owned-rows PostgREST, member A
// signed in, the real screen). MOCKED.
import 'package:circle_fitness/features/community/presentation/pods/pods_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';
import '../support/owned_rows_postgrest.dart';
import '../support/settled.dart';
import '../support/two_member_postgrest.dart';

const _pods = 'accountability_pods';
const _members = 'accountability_pod_members';

Map<String, Object?> _pod(String id, String name) => {
      'id': id,
      'name': name,
      'status': 'open',
      'member_count': 7,
      'max_members': 8,
      'description': 'Early-morning accountability for members training '
          'for their first half marathon this spring.',
      'meeting_frequency': 'Weekdays at 6:30',
    };

void main() {
  final server = OwnedRowsPostgrest();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    server.rows[_pods] = [
      _pod('p-a', 'Sunrise Half-Marathon Accountability Collective'),
      _pod('p-b', 'Lunchtime Mobility and Recovery Crew'),
      _pod('p-c', 'Weekend Long-Run Strength Circle'),
    ];
    server.rows[_members] = [
      {'pod_id': 'p-a', 'user_id': memberA},
    ];
    await signInAs(memberA);
  });

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 6));
  }

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets('$w dp at ${s}x: fits, nothing shrunk or cut', (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h * 8, s);
        await t.pumpWidget(
            const ProviderScope(child: MaterialApp(home: PodsScreen())));
        await settledFrames(t, server, step: const Duration(milliseconds: 20));
        expect(find.textContaining('Sunrise Half-Marathon'), findsWidgets,
            reason: 'premise: the pods drawn');
        expect(find.textContaining('Lunchtime Mobility'), findsWidgets,
            reason: 'premise: an open pod drawn');
        expect(overflowsIn(t, seen, find.byType(MaterialApp)), isEmpty,
            reason: 'THE defect: a row overflowed');
        expectTextNotShrunk(t, find.byType(MaterialApp), s);
        expectNoTextClipped(t, find.byType(MaterialApp));
        await close(t);
      });
    }
  }
}
