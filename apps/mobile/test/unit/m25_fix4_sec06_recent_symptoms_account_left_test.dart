import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/womens_health/data/cycle_service.dart';
import 'package:circle_fitness/features/womens_health/domain/cycle_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/two_member_postgrest.dart';

// Mission 25 · FIX4 · M25-SEC-06 (item4 REVIEW_ITEM4_SECURITY): W6's
// recentSymptomsProvider record (M24-X1-WH-SYMPTOMS) had no account check,
// unlike its EA-I4-07 siblings (whatsOnEventsProvider, compliance roster,
// clientDetailProvider). A read in flight when the member signed out or
// another account signed in was recorded as a Women's Health outage.
//
// Now the account is taken before the read, and a failure is recorded only
// if that account has not left meanwhile (`accountLeft`, still_reading.dart),
// as those siblings do. The failure is still passed on unchanged.
//
// Harness: a real (fake-served) Supabase session that can switch accounts
// (support/two_member_postgrest.dart); a fake CycleService whose read is held
// until the test fails it. MOCKED.
// HOW TO SEE IT FAIL: cycle_provider.dart from
// cplus-run/mission25/impl/FIX4/before/ (logs/SEC-06_before.log).

const _origin = 'recentSymptomsProvider';

class _Svc implements CycleService {
  final holds = <Completer<List<Map<String, dynamic>>>>[];

  @override
  Future<List<Map<String, dynamic>>> getRecentSymptoms({int limit = 14}) {
    final c = Completer<List<Map<String, dynamic>>>();
    holds.add(c);
    return c.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

void main() {
  final reported = <AppFailure>[];
  late _Svc svc;
  late ProviderContainer c;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(TwoMemberPostgrest());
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
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
    svc = _Svc();
    c = ProviderContainer(
        overrides: [cycleServiceProvider.overrideWithValue(svc)]);
    c.listen(currentUserProvider, (_, __) {});
    await until(() => c.read(currentUserProvider)?.id == memberA, 'A');
    await pumpEventQueue();
    c.listen(recentSymptomsProvider, (_, __) {});
    await until(() => svc.holds.length == 1, "A's read sent");
  });

  tearDown(() {
    resetFailureSink();
    c.dispose();
  });

  Iterable<AppFailure> records() => reported.where((f) => f.origin == _origin);

  test(
      'THE defect: another account signed in before the read failed — not '
      'recorded as an outage', () async {
    await signInAs(memberB);
    await until(() => c.read(currentUserProvider)?.id == memberB, 'B');
    svc.holds.first
        .completeError(Exception('cycle_symptoms could not be read'));
    await quiet();
    expect(records(), isEmpty,
        reason: "THE defect: A's failed read was recorded as B's outage");
  });

  test('THE defect, signed out: not recorded either', () async {
    await signOut();
    await until(() => c.read(currentUserProvider) == null, 'signed out');
    svc.holds.first
        .completeError(Exception('cycle_symptoms could not be read'));
    await quiet();
    expect(records(), isEmpty);
  });

  test('control: the same member — recorded once, and passed on', () async {
    svc.holds.first
        .completeError(Exception('cycle_symptoms could not be read'));
    await quiet();
    expect(records(), hasLength(1));
    expect(records().single.error.toString(), contains('could not be read'));
    expect(c.read(recentSymptomsProvider).hasError, isTrue,
        reason: 'the failure is passed on unchanged');
  });

  test("control: B's own read that fails is B's, and is recorded", () async {
    await signInAs(memberB);
    await until(() => c.read(currentUserProvider)?.id == memberB, 'B');
    await until(() => svc.holds.length == 2, "B's read sent");
    svc.holds.first.completeError(Exception('A: could not be read'));
    svc.holds.last.completeError(Exception('B: could not be read'));
    await quiet();
    expect([
      for (final f in records()) '${f.error}'
    ], [
      contains('B: could not be read')
    ], reason: "only B's own failure");
  });
}
