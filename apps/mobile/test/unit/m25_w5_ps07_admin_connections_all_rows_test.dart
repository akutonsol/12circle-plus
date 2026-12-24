import 'dart:convert';

import 'package:circle_fitness/features/admin/data/admin_metrics_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// M25 · PS-I4-07 (REVIEW_I4_PAGINATION_STORAGE I4-07) · Admin › Ecosystem ›
// Wearables: "Connections" are counted on the client from ONE unordered read
// of every `admin_integration_connections` row. PostgREST answers at most
// 1000 rows to one request (`max_rows`), without an error: past 1000 rows the
// counts came from an arbitrary 1000 of them.
//
// Now the rows are read a page at a time (`readAllRows`), ordered by the
// view's `id` (157:46, the user_integrations row id, not the user's), which is
// selected for the repeated-page guard. `user_id` is still not selected.
//
// The fake answers the view as PostgREST does: at most 1000 rows, from the
// requested offset, in `id` order when asked for. `admin_can` answers true.
// MOCKED.
// HOW TO SEE IT FAIL: admin_metrics_service.dart from
// cplus-run/mission25/impl/W5/before/.

const _uid = '00000000-0000-4000-8000-0000000a5407';
const _maxRows = 1000;

class _Connections extends RowCheckingPostgrest {
  _Connections() : super(_uid);

  /// The view's rows, in the server's own (insertion) order.
  final rows = <Map<String, dynamic>>[];

  /// Each read's query.
  final queries = <Map<String, String>>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    if (request.method == 'POST' && u.path.endsWith('/rest/v1/rpc/admin_can')) {
      return http.StreamedResponse(Stream.value(utf8.encode('true')), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    if (request.method == 'GET' &&
        u.path.endsWith('/rest/v1/admin_integration_connections')) {
      final q = u.queryParameters;
      queries.add(q);
      var all = List.of(rows);
      if ((q['order'] ?? '').startsWith('id')) {
        all.sort((a, b) => (a['id'] as String).compareTo(b['id'] as String));
      }
      final offset = int.tryParse(q['offset'] ?? '') ?? 0;
      final limit = int.tryParse(q['limit'] ?? '') ?? _maxRows;
      final cols = (q['select'] ?? '').split(',');
      final page = all
          .skip(offset)
          .take(limit < _maxRows ? limit : _maxRows)
          .map((r) => {
                for (final c in cols)
                  if (r.containsKey(c)) c: r[c]
              })
          .toList();
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(page))), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

void main() {
  final server = _Connections();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.rows.clear();
    server.queries.clear();
  });

  /// [n] rows; ids run in reverse of insertion order, so the server's own
  /// order and the id order differ.
  void seed(int n, {required bool Function(int i) connected}) {
    for (var i = 0; i < n; i++) {
      server.rows.add({
        'id': 'c-${(n - i).toString().padLeft(5, '0')}',
        'user_id': 'u-$i',
        'provider': i.isEven ? 'whoop' : 'garmin',
        'connected': connected(i),
      });
    }
  }

  test('1,500 rows, 900 connected: every connected row is counted', () async {
    // The last 900 inserted are the connected ones: 400 of them sit past the
    // first 1000 of the server's own order.
    seed(1500, connected: (i) => i >= 600);
    final c = await AdminMetricsService().getWearableConnections();
    expect(c, isNotNull, reason: 'premise: the caller may see it');
    expect(c!.connectedTotal, 900,
        reason: 'THE defect: one read stops at PostgREST\'s 1000 rows');
    expect(c.byProvider['whoop']! + c.byProvider['garmin']!, 900);
    expect(server.queries.map((q) => q['offset']), ['0', '1000'],
        reason: 'a page at a time');
    for (final q in server.queries) {
      final cols = q['select']!.split(',');
      expect(cols, containsAll(['id', 'provider', 'connected']));
      expect(cols, isNot(contains('user_id')),
          reason: 'the user identifier still never leaves the database');
      expect(q['order'], startsWith('id'),
          reason: 'ordered by a unique key last, so pages never overlap');
    }
  });

  test('control: a few rows are one read, counted as before', () async {
    seed(4, connected: (i) => i != 1);
    final c = await AdminMetricsService().getWearableConnections();
    expect(c!.connectedTotal, 3);
    expect(c.byProvider, {'whoop': 2, 'garmin': 1});
    expect(server.queries, hasLength(1));
  });
}
