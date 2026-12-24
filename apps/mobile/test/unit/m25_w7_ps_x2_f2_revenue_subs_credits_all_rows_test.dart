import 'dart:convert';

import 'package:circle_fitness/features/payments/data/coach_revenue_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 25 · W7 · PS-X2-F2 (REVIEW_I4_X2 F2): the coach's "Active
// subscribers", MRR and "Active packages" were computed from two single,
// unordered reads (subscriptions active/trialing, and EVERY session-credit row
// the coach ever had). PostgREST answers at most `max_rows` (1000) rows to one
// request, without an error: past 1000, both figures were computed from an
// arbitrary 1000 rows. Both reads are now paged with `readAllRows`, `id`
// selected and ordered last, as the payments read already is (PS-I4-03). No
// figure is computed differently: only every row is read.
//
// MOCKED: a signed-in Supabase (support/row_checking_postgrest.dart) whose
// `subscriptions` and `client_session_credits` answers have the hosted shape:
// at most 1000 rows per request, honouring eq / in filters, order, offset and
// limit, insertion order when no order is asked for, and only the columns
// selected. Payments answer empty.
// HOW TO SEE IT FAIL: coach_revenue_service.dart from
// cplus-run/mission25/impl/W7/before/ (logs/PS-X2-F2_before.log).

const _uid = '00000000-0000-4000-8000-0000000c7f22';
const _maxRows = 1000;

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  final tables = <String, List<Map<String, Object?>>>{
    'subscriptions': [],
    'client_session_credits': [],
  };
  final queries = <String, List<Map<String, String>>>{};

  @override
  void reset() {
    super.reset();
    for (final t in tables.values) {
      t.clear();
    }
    queries.clear();
  }

  bool _matches(Map<String, Object?> row, String col, String filter) {
    final v = '${row[col]}';
    if (filter.startsWith('eq.')) return v == filter.substring(3);
    if (filter.startsWith('in.(') && filter.endsWith(')')) {
      return filter
          .substring(4, filter.length - 1)
          .split(',')
          .map((s) => s.replaceAll('"', ''))
          .contains(v);
    }
    throw StateError('filter not faked: $col=$filter');
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    final table = u.path.split('/').last;
    final all = tables[table];
    if (all == null || request.method != 'GET') return super.send(request);
    final q = u.queryParameters;
    (queries[table] ??= []).add(q);
    const control = {'select', 'order', 'offset', 'limit'};
    var rows = [
      for (final r in all)
        if (q.entries
            .where((e) => !control.contains(e.key))
            .every((e) => _matches(r, e.key, e.value)))
          r
    ];
    final order = q['order'];
    if (order != null) {
      final keys = order.split(',').map((k) => k.split('.')).toList();
      rows.sort((a, b) {
        for (final k in keys) {
          final c = '${a[k[0]]}'.compareTo('${b[k[0]]}');
          if (c != 0) return k.contains('desc') ? -c : c;
        }
        return 0;
      });
    }
    final offset = int.tryParse(q['offset'] ?? '') ?? 0;
    final limit = int.tryParse(q['limit'] ?? '') ?? _maxRows;
    rows = rows.skip(offset).take(limit < _maxRows ? limit : _maxRows).toList();
    final cols = (q['select'] ?? '*').split(',').map((c) => c.trim()).toSet();
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode([
          for (final r in rows)
            {
              for (final e in r.entries)
                if (cols.contains('*') || cols.contains(e.key)) e.key: e.value
            }
        ]))),
        200,
        request: request,
        headers: {'content-type': 'application/json'});
  }
}

void main() {
  final server = _Server();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(server.reset);

  String pad(int i) => i.toString().padLeft(5, '0');

  Map<String, Object?> sub(int i,
          {int cents = 1000,
          String status = 'active',
          String source = 'marketplace',
          String coach = _uid}) =>
      {
        'id': 'sub-${pad(i)}',
        'coach_id': coach,
        'status': status,
        'coach_payout': cents,
        'client_source': source,
      };

  Map<String, Object?> credit(int i,
          {required int total, required int used, String coach = _uid}) =>
      {
        'id': 'cr-${pad(i)}',
        'coach_id': coach,
        'sessions_total': total,
        'sessions_used': used,
      };

  void expectPaged(String table, int requests) {
    final qs = server.queries[table]!;
    expect(qs, hasLength(requests), reason: '$table: full pages, then short');
    for (final q in qs) {
      // TIDY2 (REVIEW_W7 N7): an expectation, not a null-check error, when a
      // request names no order (or no select) at all. Same checks otherwise.
      expect(
          q['order'],
          isA<String>().having(
              (o) => o.split(',').last, 'last order key', startsWith('id.asc')),
          reason: '$table: ordered by a unique key last, or pages overlap');
      expect(
          q['select'],
          isA<String>().having((s) => s.split(',').map((c) => c.trim()),
              'selected columns', contains('id')),
          reason: '$table: the id is read, so a repeated page is seen');
    }
  }

  test(
      'THE defect: 1,200 active subscriptions (200 trialing, stored last): '
      'Active subscribers, MRR and the split count every one', () async {
    // Insertion order: 1,000 active marketplace subs ($10), then 200
    // trialing direct ones ($20). An unordered, unpaged read sees the first
    // 1000 only.
    for (var i = 0; i < 1000; i++) {
      server.tables['subscriptions']!.add(sub(1199 - i));
    }
    for (var i = 1000; i < 1200; i++) {
      server.tables['subscriptions']!.add(sub(1199 - i,
          cents: 2000, status: 'trialing', source: 'coach_invited'));
    }
    // Not this coach's, or not active: never counted.
    server.tables['subscriptions']!
      ..add(sub(5000, cents: 99900, coach: 'someone-else'))
      ..add(sub(5001, cents: 99900, status: 'canceled'));

    final m = await CoachRevenueService().getMetrics();
    expect(m['active_subscribers'], 1200.0,
        reason: 'PS-X2-F2: the count stopped at the first 1000 rows');
    expect(m['mrr'], 14000.0, reason: 'PS-X2-F2: MRR lost the rest');
    expect(m['monthly'], 14000.0);
    expect(m['lifetime'], 14000.0);
    expect(m['direct'], 4000.0);
    expect(m['marketplace'], 10000.0);
    expectPaged('subscriptions', 2);
  });

  test(
      'THE defect: 1,500 session-credit rows, the 300 still open stored '
      'last: Active packages counts them', () async {
    for (var i = 0; i < 1200; i++) {
      server.tables['client_session_credits']!
          .add(credit(1499 - i, total: 8, used: 8));
    }
    for (var i = 1200; i < 1500; i++) {
      server.tables['client_session_credits']!
          .add(credit(1499 - i, total: 8, used: 3));
    }
    server.tables['client_session_credits']!
        .add(credit(9000, total: 8, used: 0, coach: 'someone-else'));

    final m = await CoachRevenueService().getMetrics();
    expect(m['active_packages'], 300.0,
        reason: 'PS-X2-F2: the first 1000 rows were all used up');
    expectPaged('client_session_credits', 2);
  });

  test('CONTROL: a few rows are read as before, in one request each', () async {
    server.tables['subscriptions']!
      ..add(sub(1, cents: 4950, source: 'coach_invited'))
      ..add(sub(2, cents: 2499, status: 'trialing'));
    server.tables['client_session_credits']!
      ..add(credit(1, total: 4, used: 1))
      ..add(credit(2, total: 4, used: 4));
    final m = await CoachRevenueService().getMetrics();
    expect(m['active_subscribers'], 2.0);
    expect(m['mrr'], closeTo(74.49, 1e-9));
    expect(m['direct'], closeTo(49.5, 1e-9));
    expect(m['marketplace'], closeTo(24.99, 1e-9));
    expect(m['active_packages'], 1.0);
    expect(server.queries['subscriptions'], hasLength(1));
    expect(server.queries['client_session_credits'], hasLength(1));
  });
}
