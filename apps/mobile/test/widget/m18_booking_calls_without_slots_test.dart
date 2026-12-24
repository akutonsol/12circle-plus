import 'package:circle_fitness/features/booking/presentation/booking_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

/// M18 BK-2 · Book a Call decided between "No Slots" and the ready screen on
/// the coach's OPEN slots alone. Booking the coach's last slot therefore turned
/// the screen into "… hasn't published any availability yet", with the call
/// just booked, and its Cancel, nowhere on it. A member's own booked call is
/// not part of the answer about the coach's availability.
const _uid = '00000000-0000-4000-8000-0000000b0002';

void _seed(RowCheckingPostgrest s, {required bool withCall}) {
  final soon = DateTime.now().toUtc().add(const Duration(days: 2));
  s.reads['coach_client_relationships'] = [
    {
      'coach_id': 'coach-a',
      'status': 'active',
      'pending_at': null,
      'activated_at': '2026-10-01T00:00:00Z',
    },
  ];
  s.reads['public_profiles'] = [
    {
      'id': 'coach-a',
      'first_name': 'Avery',
      'last_name': 'Stone',
      'avatar_url': null,
      'coach_title': null,
      'coach_bio': null,
      'specialties': null,
    },
  ];
  // The coach has nothing open: the member booked the last slot.
  s.reads['coach_availability'] = [];
  s.reads['coaching_calls'] = [
    if (withCall)
      {
        'id': 'call-1',
        'client_id': _uid,
        'coach_id': 'coach-a',
        'availability_slot_id': 'slot-1',
        'status': 'scheduled',
        'call_type': 'check_in',
        'duration_minutes': 30,
        'scheduled_at': soon.toIso8601String(),
      },
  ];
}

void main() {
  final server = RowCheckingPostgrest(_uid);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(server.reset);

  Future<void> open(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2400);
    addTearDown(t.view.reset);
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: BookingScreen())));
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('a booked call shows, with its Cancel, when no slot is open',
      (t) async {
    _seed(server, withCall: true);
    await open(t);
    expect(find.text('Your Upcoming Calls'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);
    expect(
        find.textContaining("hasn't published any availability"), findsNothing,
        reason: 'the member has booked one of this coach\'s slots');
  });

  testWidgets('control: no calls and no slots is still "No Slots"', (t) async {
    _seed(server, withCall: false);
    await open(t);
    expect(find.textContaining("hasn't published any availability"),
        findsOneWidget);
    expect(find.text('Your Upcoming Calls'), findsNothing);
  });
}
