import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/classes/domain/whats_on_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/compliance/domain/compliance_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/two_coach_postgrest.dart';

// Mission 25 · W5 · EA-I4-07, the recording part
// (item4/REVIEW_I4_ERRORS_A11Y.md §1/§2 I4-07).
//
// Three dead-end error states said "Could not load events" (/events, from
// whatsOnEventsProvider), "Could not load compliance." (the coach's
// compliance roster) and "Could not load this client" (clientDetailProvider)
// and recorded the failure nowhere. Coach classes already records its own
// (live_class_service.dart, getMyCreatedClasses). Each read now records its
// failure once, under its own origin, and not when the account changed while
// it was asked (that is not an outage). Nothing on screen changes; adding a
// retry is the owner's (OD-M18-65).
//
// Harness: two coaches on one fake (support/two_coach_postgrest.dart), as
// m24_p4_coach_baseline_sign_failure_recorded_test.dart. MOCKED.
// HOW TO SEE IT FAIL: whats_on_provider.dart, compliance_provider.dart and
// coach_ecosystem_provider.dart from cplus-run/mission25/impl/W5/before/.

const _client = 'cl-ea07';

void main() {
  late TwoCoachPostgrest server;
  late ProviderContainer c;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = TwoCoachPostgrest();
    await initTwoMemberSupabase(server);
  });

  Future<void> until(bool Function() ok, String what) async {
    for (var i = 0; i < 400 && !ok(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(ok(), isTrue, reason: 'never: $what');
  }

  Future<void> quiet() async {
    await pumpEventQueue();
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    ]);
    c.listen(currentUserProvider, (_, __) {});
    await until(() => c.read(currentUserProvider)?.id == memberA, 'A');
    await pumpEventQueue();
  });

  tearDown(() {
    resetFailureSink();
    c.dispose();
  });

  Iterable<AppFailure> records(String origin) =>
      reported.where((f) => f.origin == origin);

  /// Listens to [p] and waits for it to settle.
  Future<AsyncValue<Object?>> settle(ProviderListenable<AsyncValue<Object?>> p,
      {String what = 'the read'}) async {
    c.listen<AsyncValue<Object?>>(p, (_, __) {});
    await until(() => c.read(p) is! AsyncLoading, what);
    return c.read(p);
  }

  /// A read held at [key] until another account has signed in, then failed.
  Future<void> failAfterSwitch(String key, void Function() start) async {
    final hold = server.holds[key] = Completer<void>();
    server.fails.add(key);
    start();
    await until(() => server.calls.contains(key), 'the read sent');
    await signInAs(memberB);
    await until(() => c.read(currentUserProvider)?.id == memberB, 'B');
    hold.complete();
    await quiet();
  }

  group("What's On events (/events: \"Could not load events\")", () {
    const origin = 'whatsOnEventsProvider';

    test('a failed read is recorded once', () async {
      server.fails.add('GET events:$memberA');
      final v = await settle(whatsOnEventsProvider);
      expect(v.hasError, isTrue, reason: 'premise: the error state');
      expect(records(origin), hasLength(1),
          reason: 'THE defect: the failure was recorded nowhere');
      expect(reported, hasLength(1), reason: 'once, under its own origin');
    });

    test('control: a read that answers records nothing', () async {
      final v = await settle(whatsOnEventsProvider);
      expect(v.hasValue, isTrue);
      expect(reported, isEmpty);
    });

    test('another account signed in before it answered: not recorded',
        () async {
      await failAfterSwitch('GET events:$memberA',
          () => c.listen(whatsOnEventsProvider, (_, __) {}));
      expect(records(origin), isEmpty, reason: "A's failure is not B's outage");
    });
  });

  group('compliance roster ("Could not load compliance.")', () {
    const origin = 'complianceRosterProvider';

    test('a failed read is recorded once', () async {
      server.fails.add('GET coach_client_relationships:$memberA');
      final v = await settle(complianceRosterProvider);
      expect(v.hasError, isTrue, reason: 'premise: the error state');
      expect(records(origin), hasLength(1),
          reason: 'THE defect: the failure was recorded nowhere');
      expect(reported, hasLength(1));
    });

    test('control: a roster that answers records nothing', () async {
      final v = await settle(complianceRosterProvider);
      expect(v.hasValue, isTrue);
      expect(reported, isEmpty);
    });

    test('another account signed in before it answered: not recorded',
        () async {
      await failAfterSwitch('GET coach_client_relationships:$memberA',
          () => c.listen(complianceRosterProvider, (_, __) {}));
      expect(records(origin), isEmpty, reason: "A's failure is not B's outage");
    });
  });

  group('client page ("Could not load this client")', () {
    const origin = 'clientDetailProvider';
    final page = clientDetailProvider(_client);

    void open() => c.read(openClientPagesProvider).opened(_client, memberA);

    test('a failed read is recorded once', () async {
      server.seed('user_profiles', memberA, [
        {'id': _client, 'first_name': 'Alma'}
      ]);
      server.fails.add('GET weight_logs:$memberA');
      open();
      final v = await settle(page);
      expect(v.hasError, isTrue, reason: 'premise: the error state');
      expect(records(origin), hasLength(1),
          reason: 'THE defect: the failure was recorded nowhere');
      expect(reported, hasLength(1));
    });

    test('a client this coach can no longer read is recorded once', () async {
      // No profile: RLS shows it only to the active coach (Mission 15 D6).
      // An answer, not an outage, recorded as the assessment read records
      // its notActiveCoach answer.
      open();
      final v = await settle(page);
      expect(v.error, isA<StateError>(), reason: 'premise');
      // M25 · W45b · B3 (REVIEW_W5 F3): under its own origin, so a refusal
      // is told apart from an outage (was `origin`).
      expect(records('$origin.noProfile'), hasLength(1));
      expect(records(origin), isEmpty);
    });

    test('control: a page that loads records nothing', () async {
      server.seed('user_profiles', memberA, [
        {'id': _client, 'first_name': 'Alma'}
      ]);
      open();
      final v = await settle(page);
      expect(v.hasValue, isTrue);
      expect(reported, isEmpty);
    });

    test('a photo whose signature failed is its own record, not the page\'s',
        () async {
      server.seed('user_profiles', memberA, [
        {'id': _client, 'first_name': 'Alma'}
      ]);
      server.seed('progress_photo_logs', memberA, [
        {
          'id': 'p1',
          'user_id': _client,
          'storage_path': '$_client/g1.jpg',
          'logged_at': '2026-12-09T08:00:00Z',
        }
      ]);
      server.fails.add('POST g1.jpg:$memberA');
      open();
      final v = await settle(page);
      expect(v.hasValue, isTrue, reason: 'premise: the page loads');
      expect(records('clientDetailProvider.signPhoto'), hasLength(1),
          reason: 'premise: recorded as before');
      expect(records(origin), isEmpty);
    });

    test('another account signed in before it answered: not recorded',
        () async {
      await failAfterSwitch('GET user_profiles:$memberA', () {
        open();
        c.listen(page, (_, __) {});
      });
      expect(records(origin), isEmpty, reason: "A's failure is not B's outage");
    });
  });
}
