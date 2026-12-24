import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/workout/data/workout_session_store.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/rest_timer_widget.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/two_member_postgrest.dart'
    show initTwoMemberSupabase, memberA, memberB, refreshSession, signInAs;
import '../support/workout_members_server.dart';

// Mission 16 · WR-3, below the screen: what a rest's overrun has already cost
// is the rest's own state, and the session's idle total is app-wide — so a
// Workout Zone built again (left and re-entered) reads them rather than
// starting from nothing. The screen-level regression tests are the "WR-3"
// group in test/widget/workout_zone_belongs_to_its_member_test.dart.

Future<void> _tick([int n = 20]) async {
  for (var i = 0; i < n; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  RestTimerState overrun() =>
      RestTimerState(DateTime.now().subtract(const Duration(seconds: 5)), 60);

  group('the overrun is charged once per rest', () {
    test('the first sighting charges; any later one does not', () {
      final first = chargeOvertimeStart(overrun());
      expect(first.charge, isTrue);
      expect(first.next.overtimeCharged, isTrue);
      expect(first.next.overtimeCharges, 1);
      final again = chargeOvertimeStart(first.next);
      expect(again.charge, isFalse,
          reason: 'a second view of the same overrun');
      expect(again.next, same(first.next));
    });

    test('intervals charge one each, up to the cap, the first −5 included', () {
      var rest = chargeOvertimeStart(overrun()).next;
      var charged = 1;
      for (var i = 0; i < 20; i++) {
        final r = chargeOvertimeInterval(rest);
        if (r.charge) charged++;
        rest = r.next;
      }
      expect(charged, kOvertimeChargeCap);
      expect(kOvertimeChargeCap, 8, reason: 'the cap the Zone always had');
      expect(rest.overtimeCharges, kOvertimeChargeCap);
    });

    test('a charged rest is still the same rest', () {
      final rest = overrun();
      final charged =
          chargeOvertimeInterval(chargeOvertimeStart(rest).next).next;
      expect(identical(rest, charged), isFalse, reason: 'premise: a new value');
      expect(rest.isSameRest(charged), isTrue);
      expect(charged.isSameRest(rest), isTrue);
      expect(charged.end, rest.end);
      expect(charged.total, rest.total);
    });

    test(
        'control: another rest, even with the same clock, is not the same rest',
        () {
      final end = DateTime.now();
      expect(
          RestTimerState(end, 60).isSameRest(RestTimerState(end, 60)), isFalse);
      expect(overrun().isSameRest(null), isFalse);
    });

    test('a new rest starts with nothing charged', () {
      final rest =
          RestTimerState(DateTime.now().add(const Duration(seconds: 90)), 90);
      expect(rest.overtimeCharged, isFalse);
      expect(rest.overtimeCharges, 0);
      expect(rest.penalizedIntervals, 0);
    });

    test('extending an overrun starts a new rest with a fresh budget', () {
      final spent = chargeOvertimeStart(overrun()).next.sawIntervals(3);
      final ext = extendRest(spent, DateTime.now());
      expect(ext.bankedOvertime, greaterThan(0));
      expect(ext.next.isSameRest(spent), isFalse);
      expect(ext.next.overtimeCharged, isFalse);
      expect(ext.next.overtimeCharges, 0);
      expect(ext.next.penalizedIntervals, 0);
    });

    test('intervals seen only ever grow', () {
      final rest = overrun().sawIntervals(4);
      expect(rest.penalizedIntervals, 4);
      expect(rest.sawIntervals(2), same(rest), reason: 'never back');
      expect(rest.sawIntervals(4), same(rest));
      expect(rest.sawIntervals(5).penalizedIntervals, 5);
    });
  });

  group("the session's idle total is the member's", () {
    late WorkoutMembersServer server;
    late ProviderContainer c;

    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      server = WorkoutMembersServer();
      await initTwoMemberSupabase(server);
    });

    setUp(() async {
      server.reset();
      await signInAs(memberA);
      c = ProviderContainer(overrides: [
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      ]);
      c.listen(restoringUserIdProvider, (_, __) {});
      await _tick();
    });

    tearDown(() => c.dispose());

    test('dropped when the account changes', () async {
      c.read(sessionIdleProvider.notifier).state =
          (sessionId: 's-a', seconds: 95);
      await signInAs(memberB);
      await _tick();
      expect(c.read(restoringUserIdProvider), memberB,
          reason: 'premise: switched');
      expect(c.read(sessionIdleProvider), isNull,
          reason: "A's idle total must not be B's starting point");
    });

    // Review of WR-3 (P3-2): idle_seconds is now saved with the clock, and a
    // checkpoint arriving after Finish wrote an older total over the one the
    // completion filed. The clock is saved only while the session runs.
    test('a late clock save does not touch a finished session', () async {
      final row = server.seedSession(memberA, workoutId: 'w', title: 'W');
      row
        ..['status'] = 'completed'
        ..['idle_seconds'] = 80
        ..['elapsed_seconds'] = 1200;
      await SupabaseWorkoutSessionStore()
          .saveElapsed(row['id'] as String, 900, idleSeconds: 50);
      expect(row['idle_seconds'], 80,
          reason: 'THE defect: an older total over the filed one');
      expect(row['elapsed_seconds'], 1200);
    });

    test('control: a running session saves its clock and idle time', () async {
      final row = server.seedSession(memberA, workoutId: 'w', title: 'W');
      await SupabaseWorkoutSessionStore()
          .saveElapsed(row['id'] as String, 900, idleSeconds: 50);
      expect(row['elapsed_seconds'], 900);
      expect(row['idle_seconds'], 50);
    });

    test('control: kept through a token refresh of the same member', () async {
      c.read(sessionIdleProvider.notifier).state =
          (sessionId: 's-a', seconds: 95);
      await refreshSession();
      await _tick();
      expect(c.read(sessionIdleProvider), (sessionId: 's-a', seconds: 95));
    });
  });

  // Review of WR-3 (P3-1): the banner asks whether an interval is new for the
  // rest before it charges; a banner built again starts from what the rest
  // has already seen.
  group('the banner', () {
    Widget host(Widget w) =>
        MaterialApp(home: Scaffold(body: Column(children: [w])));

    RestTimerWidget banner(
            {required int seeded,
            required bool Function(int) seen,
            required VoidCallback tick}) =>
        RestTimerWidget(
          endTime: DateTime.now().subtract(const Duration(seconds: 45)),
          totalSeconds: 60,
          onComplete: () {},
          penalizedIntervals: seeded,
          onIntervalsSeen: seen,
          onOvertimePenaltyTick: tick,
        );

    testWidgets('an interval the rest has already seen is not charged',
        (t) async {
      final asked = <int>[];
      var ticks = 0;
      await t.pumpWidget(host(banner(
          seeded: 0,
          seen: (n) {
            asked.add(n);
            return false;
          },
          tick: () => ticks++)));
      await t.pump(const Duration(milliseconds: 300));
      expect(asked, [2]);
      expect(ticks, 0);
      await t.pumpWidget(const SizedBox());
    });

    testWidgets('a new interval is charged', (t) async {
      var ticks = 0;
      await t.pumpWidget(
          host(banner(seeded: 0, seen: (_) => true, tick: () => ticks++)));
      await t.pump(const Duration(milliseconds: 300));
      expect(ticks, 1);
      await t.pumpWidget(const SizedBox());
    });

    testWidgets('built again for the same rest, it starts where the rest is',
        (t) async {
      final asked = <int>[];
      var ticks = 0;
      await t.pumpWidget(host(banner(
          seeded: 2,
          seen: (n) {
            asked.add(n);
            return true;
          },
          tick: () => ticks++)));
      await t.pump(const Duration(milliseconds: 300));
      expect(asked, isEmpty, reason: 'interval 2 was seen before it was built');
      expect(ticks, 0);
      await t.pumpWidget(const SizedBox());
    });
  });
}
