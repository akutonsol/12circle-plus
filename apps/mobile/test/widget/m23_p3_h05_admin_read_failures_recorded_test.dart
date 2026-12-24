import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/data/admin_metrics_service.dart';
import 'package:circle_fitness/features/admin/data/admin_trust_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_attention_queue.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 23 · P3 · H-05 (category-1 part): an admin read that failed was
// drawn as "Unavailable" and never reached the error sink, so operations
// could not learn the admin console was broken. Fixed in the service catches
// (AdminMetricsService / AdminTrustService): each failed read is recorded
// once with `reportError`, then passed on unchanged — the screens still show
// exactly what they showed.
//
// NOT IN SCOPE: a retry affordance or new wording on the admin cards (owner
// copy / new controls, category 2). Writes are not reported here: their
// screens already report them (admin_trust.resolveIncident, ...), and a
// second entry would double-count.
//
// Harness: the REAL services over a fake PostgREST that refuses every call
// with HTTP 400 (not retried by postgrest). MOCKED.
// HOW TO SEE IT FAIL: admin_metrics_service.dart and admin_trust_service.dart
// from cplus-run/mission23/p3_impl/AD/before/ (logs/H-05_before.wt.log).

/// Answers every request: [fail] → 400 with a PostgREST error body;
/// otherwise `false` for `admin_can` and `[]` / `null` for reads.
class _Server extends http.BaseClient {
  bool fail = true;
  int calls = 0;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    calls++;
    String body;
    int status = 200;
    if (fail) {
      status = 400;
      body = jsonEncode({
        'message': 'relation is unavailable',
        'code': 'XX000',
        'details': null,
        'hint': null,
      });
    } else if (request.url.path.endsWith('/rpc/admin_can')) {
      body = 'false';
    } else {
      body = '[]';
    }
    return http.StreamedResponse(Stream.value(utf8.encode(body)), status,
        request: request, headers: {'content-type': 'application/json'});
  }
}

void main() {
  late _Server server;
  late SupabaseClient client;
  final reported = <AppFailure>[];

  setUp(() {
    server = _Server();
    client =
        SupabaseClient('http://127.0.0.1:1', 'test-key', httpClient: server);
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  final metricsReads = <String, Future<Object?> Function(AdminMetricsService)>{
    'getActivityOverview': (s) => s.getActivityOverview(),
    'getUserOverview': (s) => s.getUserOverview(),
    'getEventsOverview': (s) => s.getEventsOverview(),
    'getCommunityOverview': (s) => s.getCommunityOverview(),
    'getRevenueOverview': (s) => s.getRevenueOverview(),
    'getReleaseStatus': (s) => s.getReleaseStatus(),
    'getIncidents': (s) => s.getIncidents(),
    'getTrainingOverview': (s) => s.getTrainingOverview(),
    'getWearableConnections': (s) => s.getWearableConnections(),
    'getUserDirectory': (s) => s.getUserDirectory(query: 'ana'),
    'getRoleCapabilities': (s) => s.getRoleCapabilities(),
    'getAdministratorCount': (s) => s.getAdministratorCount(),
    'getPlatformSettings': (s) => s.getPlatformSettings(),
    'getOpenReports': (s) => s.getOpenReports(),
    'canModerate': (s) => s.canModerate(),
    'canCreateEvents': (s) => s.canCreateEvents(),
    'eventDirectory': (s) => s.eventDirectory(query: 'yoga'),
    'canUpdateEvents': (s) => s.canUpdateEvents(),
    'canUpdateUsers': (s) => s.canUpdateUsers(),
  };

  final trustReads = <String, Future<Object?> Function(AdminTrustService)>{
    'getAuditEvents': (s) => s.getAuditEvents(),
    'getSecurityEvents': (s) => s.getSecurityEvents(),
    'getGuardianState': (s) => s.getGuardianState(),
    'getGovernancePolicies': (s) => s.getGovernancePolicies(),
    'canUpdateIncidents': (s) => s.canUpdateIncidents(),
    'canManageGuardian': (s) => s.canManageGuardian(),
    'canViewGuardian': (s) => s.canViewGuardian(),
  };

  group('a failed admin read is recorded once and passed on unchanged', () {
    for (final e in metricsReads.entries) {
      test('AdminMetricsService.${e.key}', () async {
        await expectLater(e.value(AdminMetricsService(client: client)),
            throwsA(isA<PostgrestException>()),
            reason: 'the failure still reaches the screen ("Unavailable")');
        expect(reported, hasLength(1),
            reason: 'THE defect: the failure never reached the sink');
        expect(reported.single.origin, 'AdminMetricsService.${e.key}');
        expect(reported.single.error, isA<PostgrestException>());
      });
    }
    for (final e in trustReads.entries) {
      test('AdminTrustService.${e.key}', () async {
        await expectLater(e.value(AdminTrustService(client: client)),
            throwsA(isA<PostgrestException>()));
        expect(reported, hasLength(1),
            reason: 'THE defect: the failure never reached the sink');
        expect(reported.single.origin, 'AdminTrustService.${e.key}');
      });
    }
  });

  group('controls', () {
    test('an answered read — "no capability" or empty — records nothing',
        () async {
      server.fail = false;
      final m = AdminMetricsService(client: client);
      final t = AdminTrustService(client: client);
      for (final read in metricsReads.values) {
        await read(m);
      }
      for (final read in trustReads.values) {
        await read(t);
      }
      expect(server.calls, greaterThan(0), reason: 'premise: reads were made');
      expect(reported, isEmpty);
    });

    test('a failed WRITE is not reported by the service (its screen does)',
        () async {
      final m = AdminMetricsService(client: client);
      final t = AdminTrustService(client: client);
      await expectLater(
          t.resolveIncident('i1', 'rotated the key'), throwsA(anything));
      await expectLater(
          m.updateUserName(userId: 'u1', firstName: 'Ana'), throwsA(anything));
      await expectLater(
          m.actOnReports('post', 'p1', 'dismiss'), throwsA(anything));
      expect(reported, isEmpty, reason: 'no double count with the screens');
    });
  });

  testWidgets(
      'the attention queue still says "Unavailable", and the failure is '
      'recorded once', (t) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        adminMetricsServiceProvider
            .overrideWithValue(AdminMetricsService(client: client)),
      ],
      child: const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: AdminAttentionQueue()),
        ),
      ),
    ));
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 20));
    }
    expect(find.text('Unavailable'), findsOneWidget,
        reason: 'what the card shows is unchanged');
    expect(reported, hasLength(1),
        reason: 'THE defect: "Unavailable" with nothing recorded');
    expect(reported.single.origin, 'AdminMetricsService.getIncidents');
    // A rebuild does not report again.
    await t.pump(const Duration(seconds: 1));
    expect(reported, hasLength(1));
  });
}
