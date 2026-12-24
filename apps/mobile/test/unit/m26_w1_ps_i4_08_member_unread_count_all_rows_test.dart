import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/notifications/data/notification_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · W1 · PS-I4-08, the member part (REVIEW_I4_PAGINATION_STORAGE
// I4-08; the coach part was M25 W3): `NotificationService.fetchUnreadCount`
// counted the `.length` of ONE read of the member's unread notifications,
// which PostgREST cuts at 1000 rows (`max_rows`) without a sign. 1,005
// unread were counted 1000. Today the member badge caps at "9+", so the cut
// is heard only through the count itself ("N unread", screen readers).
//
// Now the unread rows are read a page at a time (readAllRows: the same
// `select=id`, recipient and unread filters, ordered by `id` as its unique
// key) and counted. The account check (P0-FL-60c) is made before the read,
// before every later page, and once the read is done. A failed page fails the
// count as a failed read did (the provider's existing error), never a zero
// or a partial count; a server that repeats a page fails it too (readAllRows'
// non-progress guard) rather than counting it twice or reading forever.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B)
// with `notifications` paged by `offset` / `limit` and capped at 1000 as
// PostgREST does.
// HOW TO SEE IT FAIL: notification_service.dart from
// cplus-run/mission26/impl/W1/before/ (logs/PSI408_before.log).

class _Server extends CoachToolsServer {
  List<Map<String, Object?>> rows = [];

  /// The page (by offset) answered with a 500.
  int? failAt;

  /// Every page answered from offset 0, as a proxy that drops `offset` would.
  bool ignoreOffset = false;

  /// Runs once, before the first page is answered.
  Future<void> Function()? onFirstPage;

  @override
  void reset() {
    super.reset();
    rows = [];
    failAt = null;
    ignoreOffset = false;
    onFirstPage = null;
  }

  http.StreamedResponse _json(http.BaseRequest r, int status, Object body) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    if (!u.path.endsWith('/rest/v1/notifications') || request.method != 'GET') {
      return super.send(request);
    }
    log.add(Sent('GET', u.path, Uri.decodeFull(u.query), '',
        TwoMemberPostgrest.who(request)));
    final first = onFirstPage;
    onFirstPage = null;
    if (first != null) await first();
    final q = u.queryParameters;
    final offset = ignoreOffset ? 0 : int.parse(q['offset'] ?? '0');
    final limit = int.parse(q['limit'] ?? '1000');
    if (failAt == offset) {
      return _json(request, 500, {'message': 'page refused', 'code': 'XX000'});
    }
    final match = [
      for (final r in rows)
        if ('eq.${r['recipient_id']}' == q['recipient_id'] &&
            (q['read'] == null || 'eq.${r['read']}' == q['read']))
          {'id': r['id']}
    ];
    return _json(request, 200,
        match.skip(offset).take(limit < 1000 ? limit : 1000).toList());
  }
}

/// [n] unread notifications of [uid], ids in ascending order.
List<Map<String, Object?>> _unread(int n, String uid, [String p = 'n']) => [
      for (var i = 0; i < n; i++)
        {
          'id': '$p${i.toString().padLeft(6, '0')}',
          'recipient_id': uid,
          'read': false,
        }
    ];

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  Iterable<Sent> reads() => server.log.where((s) => s.table == 'notifications');
  Future<int> count() => NotificationService().fetchUnreadCount(owner: memberA);

  for (final (n, pages) in [
    (1005, 2),
    (1001, 2),
    (2500, 3),
  ]) {
    test('THE defect: $n unread are counted $n, not 1000', () async {
      server.rows = _unread(n, memberA);
      expect(await count(), n,
          reason: 'PS-I4-08: one read, cut at max_rows (1000)');
      expect(reads().map((s) => s.who), List.filled(pages, memberA),
          reason: 'a page at a time, every page as A');
      expect(reported, isEmpty);
    });
  }

  test('exactly a page (1000): 1000, then one short page ends it', () async {
    server.rows = _unread(1000, memberA);
    expect(await count(), 1000);
    expect(reads(), hasLength(2),
        reason: 'a full page is followed by the next; an empty one ends it');
  });

  test('control: fewer than a page (999) is one read, as before', () async {
    server.rows = _unread(999, memberA);
    expect(await count(), 999);
    expect(reads(), hasLength(1));
  });

  test('control: none unread is 0, one read', () async {
    server.rows = [
      ..._unread(3, memberB, 'b'),
      {'id': 'r1', 'recipient_id': memberA, 'read': true},
    ];
    expect(await count(), 0);
    expect(reads(), hasLength(1));
  });

  test(
      'THE defect: past a page, only her own unread rows are counted (1200 '
      'of hers among others)', () async {
    server.rows = [
      ..._unread(1200, memberA),
      ..._unread(700, memberB, 'b'),
      for (var i = 0; i < 50; i++)
        {'id': 'r$i', 'recipient_id': memberA, 'read': true},
    ];
    expect(await count(), 1200);
  });

  test(
      'the same read as before (select=id, her unread rows), ordered by id '
      'as its unique key', () async {
    server.rows = _unread(3, memberA);
    await count();
    final q = reads().single.query;
    expect(q, contains('select=id'));
    expect(q, contains('recipient_id=eq.$memberA'));
    expect(q, contains('read=eq.false'));
    final order = RegExp(r'(?:^|&)order=([^&]*)').firstMatch(q)?.group(1);
    expect(order, isNotNull, reason: 'pages need a stable order');
    expect(order!.split(',').last, startsWith('id.'),
        reason: 'id last: the unique tie-break');
  });

  test(
      'a later page fails: the count fails as a failed read does, never 0 '
      'nor the first page\'s 1000', () async {
    server
      ..rows = _unread(1500, memberA)
      ..failAt = 1000;
    Object? out;
    try {
      out = await count();
    } catch (e) {
      out = e;
    }
    expect(out, isA<PostgrestException>(),
        reason: 'a partial count would be told as the whole');
    expect(reads(), hasLength(2), reason: 'premise: page 2 was asked for');
  });

  test('control: the first page fails: the count fails, as before', () async {
    server
      ..rows = _unread(10, memberA)
      ..failAt = 0;
    await expectLater(count(), throwsA(isA<PostgrestException>()));
  });

  test(
      'a server that repeats the same full page: the count fails, never '
      'counts it twice nor reads forever', () async {
    server
      ..rows = _unread(2500, memberA)
      ..ignoreOffset = true;
    Object? out;
    try {
      out = await count();
    } catch (e) {
      out = e;
    }
    expect(
        out,
        isA<StateError>()
            .having((e) => e.message, 'message', contains('did not advance')),
        reason: 'the repeated page was counted (or the cut 1000 returned)');
    expect(reads(), hasLength(2), reason: 'it stops at the repeat');
  });

  test(
      'B signs in while the first page is out: no later page is asked for on '
      "B's token; the count fails", () async {
    server
      ..rows = _unread(1500, memberA)
      ..onFirstPage = () => signInAs(memberB);
    await expectLater(count(), throwsA(isA<StateError>()));
    expect(server.log.where((s) => s.who == memberB), isEmpty,
        reason: "A's notifications would be read on B's token");
  });

  test('control: nobody of hers signed in: refused before any read', () async {
    await signInAs(memberB);
    await expectLater(count(), throwsA(isA<StateError>()));
    expect(reads(), isEmpty);
  });
}
