import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/data/admin_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/failing_reads_postgrest.dart';
import '../support/row_checking_postgrest.dart';
import '../support/rpc_answering_postgrest.dart';

// Mission 24 · Item 3 · H-05r (the residual of M23 · H-05).
//
// The Admin Console's two reads — AdminService.getPlatformStats
// (`admin_platform_stats`) and getRecentUsers (`admin_recent_users`) — had no
// catch: a failure reached the dashboard's error card and was never
// recorded, so operations could not learn the console was broken. M23 fixed
// the same gap in AdminMetricsService / AdminTrustService; AdminService was
// left out. Each read is now recorded once with `reportError`
// ('AdminService.<method>') and rethrown unchanged — the card shows what it
// showed. Same convention as the other admin services.
//
// Harness: the REAL service over the shared fake PostgREST (an RPC refused
// with 500, or a request that never arrives). RPCs are POSTs, which postgrest
// does not retry. MOCKED.
// HOW TO SEE IT FAIL: admin_service.dart from
// cplus-run/mission24/impl/I3_C/before/ (logs/H-05r_before.log).

const _uid = '00000000-0000-4000-8000-0000000f2405';

void main() {
  late RpcAnsweringPostgrest server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RpcAnsweringPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  List<String> origins() => reported.map((f) => f.origin).toList();

  final reads = <String, (String, Future<Object?> Function(AdminService))>{
    'getPlatformStats': ('admin_platform_stats', (s) => s.getPlatformStats()),
    'getRecentUsers': ('admin_recent_users', (s) => s.getRecentUsers()),
  };

  for (final MapEntry(key: method, value: (rpc, read)) in reads.entries) {
    group('AdminService.$method', () {
      test('a refused read is recorded once and rethrown unchanged', () async {
        server.rpcFailures[rpc] = ReadFailure.server;
        await expectLater(
            read(AdminService()), throwsA(isA<PostgrestException>()),
            reason: 'the failure still reaches the error card');
        expect(origins(), ['AdminService.$method'],
            reason: 'THE defect: the failure never reached the sink');
        expect(reported.single.error, isA<PostgrestException>());
      });

      test('a request that never arrived is recorded, rethrown as itself',
          () async {
        server.rpcFailures[rpc] = ReadFailure.network;
        await expectLater(
            read(AdminService()), throwsA(isA<http.ClientException>()),
            reason: 'unchanged, so the screen can still tell a connection '
                'problem apart');
        expect(origins(), ['AdminService.$method'],
            reason: 'THE defect: the failure never reached the sink');
      });
    });
  }

  group('controls: an answered read records nothing', () {
    test('getPlatformStats returns the figures', () async {
      server.rpcAnswers['admin_platform_stats'] = {'total_users': 12};
      expect(await AdminService().getPlatformStats(), {'total_users': 12});
      expect(reported, isEmpty);
    });

    test('getRecentUsers returns the rows', () async {
      server.rpcAnswers['admin_recent_users'] = [
        {'id': 'u1', 'first_name': 'Ana'}
      ];
      expect(await AdminService().getRecentUsers(limit: 5), [
        {'id': 'u1', 'first_name': 'Ana'}
      ]);
      expect(reported, isEmpty);
    });

    test('an unexpected shape is still the empty answer, not a failure',
        () async {
      server.rpcAnswers['admin_platform_stats'] = null;
      server.rpcAnswers['admin_recent_users'] = null;
      expect(await AdminService().getPlatformStats(), isEmpty);
      expect(await AdminService().getRecentUsers(), isEmpty);
      expect(reported, isEmpty);
    });
  });

  test(
      'through the dashboard providers: the error still arrives, recorded '
      'once each', () async {
    server.rpcFailures['admin_platform_stats'] = ReadFailure.server;
    server.rpcFailures['admin_recent_users'] = ReadFailure.server;
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await expectLater(c.read(platformStatsProvider.future),
        throwsA(isA<PostgrestException>()));
    await expectLater(
        c.read(recentUsersProvider.future), throwsA(isA<PostgrestException>()));
    expect(origins()..sort(),
        ['AdminService.getPlatformStats', 'AdminService.getRecentUsers'],
        reason: 'THE defect: the dashboard drew its error card with nothing '
            'recorded');
  });
}
