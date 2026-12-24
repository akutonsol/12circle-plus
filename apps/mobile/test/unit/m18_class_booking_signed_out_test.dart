import 'package:circle_fitness/features/classes/data/live_class_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/two_member_postgrest.dart';

// M18 · a booking asked for with nobody signed in (the session ended under an
// open class screen) was answered 'confirmed' by `LiveClassService.bookClass`
// with nothing sent: the class read "booked" and the member was never on it.
// `cancelBooking` returned as if the seat had been given back. Both now
// refuse, as `LiveChallengeService.join` does (StateError 'not signed in'),
// so the screen's failure path says it did not happen.
//
// HOW TO SEE IT FAIL: restore lib/features/classes/data/live_class_service.dart
// from cplus-run/mission18/before_copies/class_signed_out/.

void main() {
  final server = TwoMemberPostgrest();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(server.reset);

  List<String> bookingCalls() => [
        for (final c in server.calls)
          if (c.contains('class_bookings')) c
      ];

  test('signed out: a booking is refused, not reported as confirmed', () async {
    await signInAs(memberA);
    await signOut();
    await expectLater(
        LiveClassService().bookClass('class-1'), throwsA(isA<StateError>()),
        reason: "THE defect: 'confirmed' with no booking made");
    expect(bookingCalls(), isEmpty);
  });

  test('signed out: a cancellation is refused, not reported as done', () async {
    await signInAs(memberA);
    await signOut();
    await expectLater(
        LiveClassService().cancelBooking('class-1'), throwsA(isA<StateError>()),
        reason: 'THE defect: returned as if the seat were given back');
    expect(bookingCalls(), isEmpty);
  });

  test('control: signed in, the cancellation is sent as the member', () async {
    await signInAs(memberA);
    await LiveClassService().cancelBooking('class-1');
    expect(bookingCalls(), ['PATCH class_bookings:$memberA']);
  });
}
