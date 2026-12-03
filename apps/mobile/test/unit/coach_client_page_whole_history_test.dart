import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/two_coach_postgrest.dart';

// The coach's client page (`clientDetailProvider`), module 2.
//
// C-APP-06 · Two `active` program assignments for one client are reachable
// today (DD-B1: `assignProgram`'s "replace" runs under RLS and cannot see
// another coach's, or the self-guided generator's, row). The client's own
// program read already takes the newest (`getMyAssignedProgram`); this read
// still ended `.maybeSingle()`, which THROWS on two rows -- so the coach's
// whole client page failed, every tab, for as long as both rows existed.
//
// C-APP-07 · "Total Logged", "Current Streak" and "Avg / Week" on the Progress
// tab were computed from `.limit(20)` sessions: Total Logged never exceeded 20
// and the streak never exceeded 20 days.

const _client = 'cl-6';

/// [TwoCoachPostgrest], with `order`, `offset` and `limit` applied to reads as
/// PostgREST applies them (it ignores them).
class _Server extends TwoCoachPostgrest {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final res = await super.send(request);
    final q = request.url.queryParameters;
    if (request.method != 'GET' || request.url.path.startsWith('/auth/')) {
      return res;
    }
    final body = jsonDecode(await res.stream.bytesToString());
    Object? out = body;
    if (body is List) {
      final rows = [for (final r in body) Map<String, Object?>.from(r as Map)];
      final order = q['order'];
      if (order != null) {
        final keys = [
          for (final k in order.split(','))
            (k.split('.').first, k.contains('.desc'))
        ];
        rows.sort((a, b) {
          for (final (col, desc) in keys) {
            final c = '${a[col]}'.compareTo('${b[col]}');
            if (c != 0) return desc ? -c : c;
          }
          return 0;
        });
      }
      final offset = int.tryParse(q['offset'] ?? '') ?? 0;
      final limit = int.tryParse(q['limit'] ?? '') ?? rows.length;
      out = rows.skip(offset).take(limit).toList();
    }
    return http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(out))),
        res.statusCode,
        request: request, headers: {'content-type': 'application/json'});
  }
}

void main() {
  late _Server server;
  late ProviderContainer c;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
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
    server
      ..seed('user_profiles', memberA, [
        {'id': _client, 'first_name': 'Alma'}
      ])
      ..seed('workout_program_assignments', memberA, [
        {'id': 'as-old', 'client_id': _client, 'status': 'active',
         'program_id': 'p-old', 'assigned_at': '2026-10-01T09:00:00+00:00',
         'workout_programs': {'name': 'Old Block'}},
        {'id': 'as-new', 'client_id': _client, 'status': 'active',
         'program_id': 'p-new', 'assigned_at': '2026-11-20T09:00:00+00:00',
         'workout_programs': {'name': 'New Block'}},
      ])
      ..seed('workout_sessions', memberA, [
        for (var d = 0; d < 26; d++)
          {
            'id': 'ws-$d',
            'user_id': _client,
            'status': 'completed',
            'workout_title': 'Day $d',
            'completed_at': DateTime.utc(2026, 11, 28 - d, 12).toIso8601String(),
            'duration_seconds': 1800,
          },
      ]);
  });

  tearDown(() {
    resetFailureSink();
    c.dispose();
  });

  Future<AsyncValue<Map<String, dynamic>>> read() async {
    c.read(openClientPagesProvider).opened(_client, memberA);
    final p = clientDetailProvider(_client);
    c.listen<AsyncValue<Object?>>(p, (_, __) {});
    await until(() => !c.read(p).isLoading, 'the page read');
    return c.read(p);
  }

  test('C-APP-06 · two active assignments: the page loads, with the newest',
      () async {
    final page = await read();
    expect(page.hasError, isFalse,
        reason: 'THE defect: .maybeSingle() threw on two active rows: '
            '${page.error}');
    final assignment = page.requireValue['program_assignment'] as Map?;
    expect(assignment?['id'], 'as-new');
  });

  test('C-APP-07 · every completed session reaches the Progress figures',
      () async {
    server.data['workout_program_assignments']!.clear();
    final page = await read();
    expect((page.requireValue['workout_logs'] as List).length, 26,
        reason: 'THE defect: Total Logged and the streak saw only 20');
    expect(((page.requireValue['workout_logs'] as List).first as Map)['workout_title'],
        'Day 0', reason: 'newest first, as Recent Sessions reads them');
  });
}
