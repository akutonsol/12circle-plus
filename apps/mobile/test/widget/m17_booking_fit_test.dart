// Mission 17 · UX-63 · Booking (a member books a session with their coach)
// at every phone and text size.
//
// Booking had no fit test. This runs it with an active coach (a long name),
// an open slot and a booked call, at 4 phones × 4 text sizes: no row
// overflows, no text is shrunk or cut.
//
// Harness: booking_keeps_its_owner_test's (the member-switch PostgREST,
// member A signed in, the real screen). MOCKED.
import 'package:circle_fitness/features/booking/presentation/booking_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';
import '../support/member_switch_server.dart';

void main() {
  final server = MemberSwitchServer();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    final soon = DateTime.now().toUtc().add(const Duration(days: 2));
    final later = soon.add(const Duration(hours: 3));
    server.rows.addAll({
      'coach_client_relationships': {
        memberA: [
          {
            'coach_id': 'coach-a',
            'status': 'active',
            'activated_at': '2026-10-01T00:00:00Z',
          }
        ],
      },
      'public_profiles': {
        memberA: [
          {
            'id': 'coach-a',
            'first_name': 'Alexandria-Josephine',
            'last_name': 'Okonkwo-Barrington',
          }
        ],
      },
      'coach_availability': {
        memberA: [
          {
            'id': 'slot-a',
            'coach_id': 'coach-a',
            'type': 'check_in',
            'duration_minutes': 30,
            'slot_time': later.toIso8601String(),
          }
        ],
      },
      'coaching_calls': {
        memberA: [
          {
            'id': 'call-a',
            'client_id': memberA,
            'coach_id': 'coach-a',
            'status': 'scheduled',
            'call_type': 'check_in',
            'duration_minutes': 30,
            'scheduled_at': soon.toIso8601String(),
          }
        ],
      },
    });
  });

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets('$w dp at ${s}x: fits, nothing shrunk or cut', (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h * 6, s);
        await t.pumpWidget(
            const ProviderScope(child: MaterialApp(home: BookingScreen())));
        await settle(t);
        expect(find.textContaining('Alexandria'), findsWidgets,
            reason: 'premise: the coach and the call drawn');
        expect(overflowsIn(t, seen, find.byType(MaterialApp)), isEmpty,
            reason: 'THE defect: a row overflowed');
        expectTextNotShrunk(t, find.byType(MaterialApp), s);
        expectNoTextClipped(t, find.byType(MaterialApp));
        await close(t);
      });
    }
  }
}
