import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/two_member_postgrest.dart';

// Mission 27 · D-02: the shared "a write landed" signal (landed_writes.dart).
//
// A screen that reads its rows into its own State subscribes with onLanded;
// the screen that made a write calls sayLanded once it lands (from: itself,
// so it does not read twice). Only listeners taken by the account that made
// the write hear it, and only while that account is the one signed in.
//
// MOCKED: TwoMemberPostgrest's real auth client (A and B on one device).

Future<void> _turn() => Future<void>.delayed(Duration.zero);

void main() {
  final server = TwoMemberPostgrest();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
  });

  test(
      'a write by the account signed in reaches every listener of that data, once',
      () async {
    var first = 0, second = 0, other = 0;
    final a = onLanded(LandedData.booking, () => first++);
    final b = onLanded(LandedData.booking, () => second++);
    final c = onLanded(LandedData.progress, () => other++);
    sayLanded(LandedData.booking, memberA);
    await _turn();
    expect((first, second, other), (1, 1, 0));
    await a.cancel();
    await b.cancel();
    await c.cancel();
  });

  test("another account's write is not heard", () async {
    var heard = 0;
    final s = onLanded(LandedData.booking, () => heard++);
    sayLanded(LandedData.booking, memberB);
    await _turn();
    expect(heard, 0);
    await s.cancel();
  });

  test('a write with no known owner is not heard', () async {
    var heard = 0;
    final s = onLanded(LandedData.booking, () => heard++);
    sayLanded(LandedData.booking, null);
    await _turn();
    expect(heard, 0);
    await s.cancel();
  });

  test('nothing is heard while signed out', () async {
    var heard = 0;
    final s = onLanded(LandedData.booking, () => heard++);
    await signOut();
    sayLanded(LandedData.booking, memberA);
    await _turn();
    expect(heard, 0);
    await s.cancel();
  });

  test('A -> B -> A: a write of A heard after A is back', () async {
    var heard = 0;
    final s = onLanded(LandedData.coachBusiness, () => heard++);
    await signInAs(memberB);
    sayLanded(LandedData.coachBusiness, memberA);
    await _turn();
    expect(heard, 0, reason: 'B is signed in');
    await signInAs(memberA);
    sayLanded(LandedData.coachBusiness, memberA);
    await _turn();
    expect(heard, 1);
    await s.cancel();
  });

  test('the owner is checked again when the news is delivered', () async {
    var heard = 0;
    final s = onLanded(LandedData.pods, () => heard++);
    // Said as A; B arrives before the listener runs (held by a pause).
    s.pause();
    sayLanded(LandedData.pods, memberA);
    await signInAs(memberB);
    s.resume();
    await _turn();
    expect(heard, 0);
    await s.cancel();
  });

  test("the screen that made the write does not hear its own news; others do",
      () async {
    final sender = Object();
    var own = 0, other = 0;
    final a = onLanded(LandedData.booking, () => own++, self: sender);
    final b = onLanded(LandedData.booking, () => other++, self: Object());
    sayLanded(LandedData.booking, memberA, from: sender);
    await _turn();
    expect((own, other), (0, 1));
    await a.cancel();
    await b.cancel();
  });

  test("a listener taken as B hears nothing of A's, even with A back (B1-F4)",
      () async {
    await signInAs(memberB);
    var heard = 0;
    final s = onLanded(LandedData.booking, () => heard++);
    await signInAs(memberA);
    sayLanded(LandedData.booking, memberA);
    await _turn();
    expect(heard, 0, reason: "B's tree is going; its read would be A's");
    await s.cancel();
  });

  test('a listener taken while signed out hears nothing', () async {
    await signOut();
    var heard = 0;
    final s = onLanded(LandedData.booking, () => heard++);
    await signInAs(memberA);
    sayLanded(LandedData.booking, memberA);
    await _turn();
    expect(heard, 0);
    await s.cancel();
  });

  test(
      'news said while signed out is dropped, even with A back before delivery',
      () async {
    var heard = 0;
    final s = onLanded(LandedData.booking, () => heard++);
    s.pause();
    await signOut();
    sayLanded(LandedData.booking, memberA);
    await signInAs(memberA);
    s.resume();
    await _turn();
    expect(heard, 0);
    await s.cancel();
  });

  test('a cancelled listener hears nothing, and is counted once', () async {
    final before = landedListenerCount;
    var heard = 0;
    // M32 M27T · FR-F8: weeklyReview (unused by lib) was removed; any value
    // serves here.
    final s = onLanded(LandedData.pods, () => heard++);
    expect(landedListenerCount, before + 1);
    await s.cancel();
    await s.cancel();
    expect(landedListenerCount, before);
    sayLanded(LandedData.pods, memberA);
    await _turn();
    expect(heard, 0);
  });
}
