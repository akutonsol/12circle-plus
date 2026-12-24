import 'dart:convert';

import 'package:circle_fitness/features/payments/data/coach_revenue_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 24 · Item 4 · PS-I4-03 (REVIEW_I4_PAGINATION_STORAGE I4-03): the
// coach's "Lifetime", "This month" and the Marketplace / Direct split were
// summed from ONE unordered, unpaged read of every paid payment.
//
// PostgREST answers at most `max_rows` (1000) rows to one request, without an
// error and, with no ORDER BY, in no particular order. A coach with 1,001 or
// more paid payments read a Lifetime short by the rest -- and because the
// 1000 rows returned are arbitrary, this month's payments could be among the
// ones dropped, so "This month" read short too. The read is now paged with
// `readAllRows`, `id` selected and ordered last, as at the other call sites.
//
// MOCKED: a signed-in Supabase (support/row_checking_postgrest.dart) whose
// `payments` answer is the hosted one's shape: at most 1000 rows per
// request, honouring order / offset / limit, and insertion order when no
// order is asked for. Subscriptions and session credits answer empty.
// HOW TO SEE IT FAIL: coach_revenue_service.dart from cplus-run/mission24/
// impl/I4_X2/before/ (logs/I4-03_before.log).

const _uid = '00000000-0000-4000-8000-0000000c4403';
const _maxRows = 1000;

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  final payments = <Map<String, Object?>>[];
  final paymentQueries = <Map<String, String>>[];

  /// A page after the first answers 500.
  bool failLaterPages = false;

  @override
  void reset() {
    super.reset();
    payments.clear();
    paymentQueries.clear();
    failLaterPages = false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    if (!u.path.endsWith('/rest/v1/payments') || request.method != 'GET') {
      return super.send(request);
    }
    final q = u.queryParameters;
    paymentQueries.add(q);
    var rows = [
      for (final p in payments)
        if ('eq.${p['coach_id']}' == q['coach_id'] &&
            'eq.${p['status']}' == q['status'])
          p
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
    if (failLaterPages && offset > 0) {
      return http.StreamedResponse(
          Stream.value(
              utf8.encode(jsonEncode({'message': 'refused', 'code': 'XX000'}))),
          500,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    final limit = int.tryParse(q['limit'] ?? '') ?? _maxRows;
    rows = rows.skip(offset).take(limit < _maxRows ? limit : _maxRows).toList();
    // Only the columns asked for, as PostgREST answers.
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

  Map<String, Object?> payment(int i,
          {required int cents,
          required String source,
          required String createdAt,
          String coach = _uid,
          String status = 'paid'}) =>
      {
        'id': 'pay-${pad(i)}',
        'coach_id': coach,
        'status': status,
        'coach_payout': cents,
        'client_source': source,
        'created_at': createdAt,
      };

  test(
      '1,200 paid payments, this month\'s 50 stored last: Lifetime, This '
      'month and the split count every one', () async {
    final now = DateTime.now().toUtc().toIso8601String();
    // Insertion order: 1,150 older marketplace payments ($10), then this
    // month's 50 direct ones ($20). An unordered, unpaged read (the first
    // 1000) never sees this month's.
    for (var i = 0; i < 1150; i++) {
      server.payments.add(payment(1199 - i,
          cents: 1000,
          source: 'marketplace',
          createdAt: '2025-01-15T12:00:00Z'));
    }
    for (var i = 1150; i < 1200; i++) {
      server.payments.add(payment(1199 - i,
          cents: 2000, source: 'coach_invited', createdAt: now));
    }
    // Not this coach's, or not paid: never counted.
    server.payments
      ..add(payment(5000,
          cents: 99900,
          source: 'marketplace',
          createdAt: now,
          coach: 'someone-else'))
      ..add(payment(5001,
          cents: 99900,
          source: 'marketplace',
          createdAt: now,
          status: 'refunded'));

    final m = await CoachRevenueService().getMetrics();
    expect(m['lifetime'], 12500.0,
        reason: 'THE defect: Lifetime stopped at the first 1000 rows');
    expect(m['monthly'], 1000.0,
        reason: 'THE defect: this month\'s payments were among the rows '
            'dropped');
    expect(m['direct'], 1000.0);
    expect(m['marketplace'], 11500.0);
    expect(m['mrr'], 0.0);
    expect(server.paymentQueries, hasLength(2),
        reason: 'a full page, then a short one');
    for (final q in server.paymentQueries) {
      expect(q['order']!.split(',').last, startsWith('id.asc'),
          reason: 'pages are ordered by a unique key last, or they overlap '
              'or skip');
      expect(q['select']!.split(',').map((c) => c.trim()), contains('id'),
          reason: 'the id is read, so a repeated page is seen');
    }
  });

  test('control: a few payments read as before, in one request', () async {
    final now = DateTime.now().toUtc().toIso8601String();
    server.payments
      ..add(payment(1,
          cents: 4950,
          source: 'coach_invited',
          createdAt: '2025-03-01T00:00:00Z'))
      ..add(payment(2, cents: 2499, source: 'marketplace', createdAt: now));
    final m = await CoachRevenueService().getMetrics();
    expect(m['lifetime'], closeTo(74.49, 1e-9));
    expect(m['monthly'], closeTo(24.99, 1e-9));
    expect(m['direct'], closeTo(49.5, 1e-9));
    expect(m['marketplace'], closeTo(24.99, 1e-9));
    expect(server.paymentQueries, hasLength(1));
  });

  test(
      'a failed later page fails the read: no figure from part of the rows '
      '(EC-14)', () async {
    for (var i = 0; i < 1001; i++) {
      server.payments.add(payment(i,
          cents: 100,
          source: 'marketplace',
          createdAt: '2025-01-15T12:00:00Z'));
    }
    server.failLaterPages = true;
    await expectLater(
        CoachRevenueService().getMetrics(), throwsA(isA<PostgrestException>()));
  });
}
