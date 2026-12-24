import 'dart:convert';

import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_ecosystem_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_metric_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// M25 · PS-I4-06 (REVIEW_I4_PAGINATION_STORAGE I4-06) · Admin › Ecosystem ›
// Moderation queue: the "Open reports" tile was `reports.length` of the
// queue's first page (`limit 50`), so with 51 or more open reports it read 50.
//
// Now the same request asks PostgREST for its exact count (`Prefer:
// count=exact`, answered in Content-Range), under the same `admin_can` gate,
// and the tile shows that count. The list stays one page of 50.
//
// The fake answers `content_reports` as PostgREST does: at most `limit` rows,
// and, when a count is asked for, `Content-Range: 0-(k-1)/n` with n every
// row the read matches. `admin_can` answers true. MOCKED.
// HOW TO SEE IT FAIL: admin_metrics_service.dart and admin_ecosystem_screen.dart
// from cplus-run/mission25/impl/W5/before/.

const _uid = '00000000-0000-4000-8000-0000000a5406';

class _Queue extends RowCheckingPostgrest {
  _Queue() : super(_uid);

  /// The open reports, oldest first.
  final open = <Map<String, dynamic>>[];

  /// Each `content_reports` request: its query and whether it asked a count.
  final requests = <({Map<String, String> query, bool counted})>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    if (request.method == 'POST' && u.path.endsWith('/rest/v1/rpc/admin_can')) {
      return http.StreamedResponse(Stream.value(utf8.encode('true')), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    if (request.method == 'GET' &&
        u.path.endsWith('/rest/v1/content_reports')) {
      final q = u.queryParameters;
      final counted =
          request.headers['Prefer']?.contains('count=exact') ?? false;
      requests.add((query: q, counted: counted));
      final limit = int.tryParse(q['limit'] ?? '') ?? 1000;
      final page = open.take(limit).toList();
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(page))), 200,
          request: request,
          headers: {
            'content-type': 'application/json',
            if (counted)
              'content-range':
                  open.isEmpty ? '*/0' : '0-${page.length - 1}/${open.length}',
          });
    }
    return super.send(request);
  }
}

void main() {
  final server = _Queue();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.open.clear();
    server.requests.clear();
  });

  Future<void> open(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      overrides: [
        // Every other read on the page is answered "not your role", as the
        // ecosystem screen test does, so only the queue goes to the server.
        adminCommunityOverviewProvider.overrideWith((_) async => null),
        adminEventsOverviewProvider.overrideWith((_) async => null),
        adminTrainingOverviewProvider.overrideWith((_) async => null),
        adminRevenueOverviewProvider.overrideWith((_) async => null),
        adminWearableConnectionsProvider.overrideWith((_) async => null),
        adminCanModerateProvider.overrideWith((_) async => false),
        adminCanCreateEventsProvider.overrideWith((_) async => false),
        adminEventDirectoryProvider.overrideWith((_) async => null),
        adminCanUpdateEventsProvider.overrideWith((_) async => false),
      ],
      child: const MaterialApp(home: AdminEcosystemScreen()),
    ));
    await t.pumpAndSettle();
  }

  void reports(int n) {
    for (var i = 0; i < n; i++) {
      server.open.add({
        'id': 'r-${i.toString().padLeft(3, '0')}',
        'target_type': 'post',
        'target_id': 'p-$i',
        'reason': 'reason $i',
        'created_at': '2026-12-01T10:00:00Z',
      });
    }
  }

  /// The figure the "Open reports" tile shows.
  Finder tileShowing(String figure) => find.descendant(
      of: find.ancestor(
          of: find.text('Open reports'),
          matching: find.byType(AdminMetricTile)),
      matching: find.text(figure));

  testWidgets('51 open reports: the tile says 51, the list is still one page',
      (t) async {
    reports(51);
    await open(t);
    expect(server.requests, hasLength(1),
        reason: 'one read, the list and its count together');
    expect(server.requests.single.query['limit'], '50',
        reason: 'the list stays one page of 50');
    expect(tileShowing('51'), findsOneWidget,
        reason: 'THE defect: the tile counted the 50 rows of the page');
    expect(tileShowing('50'), findsNothing);
  });

  testWidgets('120 open reports: the tile says 120', (t) async {
    reports(120);
    await open(t);
    expect(tileShowing('120'), findsOneWidget);
  });

  testWidgets('control: 3 open reports read 3, as before', (t) async {
    reports(3);
    await open(t);
    expect(tileShowing('3'), findsOneWidget);
  });

  testWidgets('control: none open is still "none open"', (t) async {
    await open(t);
    expect(find.text('none open'), findsOneWidget);
    expect(find.text('Open reports'), findsNothing);
  });
}
