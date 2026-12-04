import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/two_coach_postgrest.dart';

/// R3-19 (lead, Phase 5). The coach's client page found the client's three
/// onboarding photos by GUESSING: front/side/back × five extensions, one
/// signed-URL request at a time, up to 15 round trips on every open. They
/// are now asked for in one request; the first existing extension still wins.

const _client = 'cl-1';

void main() {
  late TwoCoachPostgrest server;
  late ProviderContainer c;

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

  setUp(() async {
    server.reset();
    setFailureSink((_) {});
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

  test('one request finds every side, first existing extension wins', () async {
    server
      ..seed('user_profiles', memberA, [
        {'id': _client, 'first_name': 'Alma'}
      ])
      ..photos.addAll(
          ['$_client/front.jpg', '$_client/front.png', '$_client/back.webp']);
    final p = clientDetailProvider(_client);
    c.read(openClientPagesProvider).opened(_client, memberA);
    c.listen<AsyncValue<Object?>>(p, (_, __) {});
    await until(() => c.read(p) is AsyncData, 'the page');

    final detail = c.read(p).requireValue;
    final photos = detail['onboarding_photos'] as Map;
    expect(photos.keys, unorderedEquals(['front', 'back']));
    expect(photos['front'], contains('front.jpg'));
    expect(photos['back'], contains('back.webp'));

    final signs = server.calls.where((k) => k.startsWith('POST ')).toList();
    expect(signs, hasLength(1), reason: 'one request per guess: $signs');
  });

  test('the request failing shows no photos and still answers the page', () async {
    server
      ..seed('user_profiles', memberA, [
        {'id': _client, 'first_name': 'Alma'}
      ])
      ..fails.add('POST progress-photos:$memberA');
    final p = clientDetailProvider(_client);
    c.read(openClientPagesProvider).opened(_client, memberA);
    c.listen<AsyncValue<Object?>>(p, (_, __) {});
    await until(() => c.read(p) is! AsyncLoading, 'the page');
    expect((c.read(p).requireValue['onboarding_photos'] as Map), isEmpty);
  });
}
