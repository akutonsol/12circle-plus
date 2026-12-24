import 'dart:convert';

import 'package:circle_fitness/core/utils/read_all_rows.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 25 · FIX4 · M25-DI-03 (item4 REVIEW_ITEM4_DATA_INTEGRITY):
// `readAllRows` pages by offset. A row inserted AHEAD of the read between two
// of its requests (newest first, as vendor registrations and the coach's
// week workouts read) pushes the last row of one page onto the next as well:
// that row was returned twice — one attendee listed twice, "N registered"
// one too many.
//
// Now rows are de-duplicated by `id` across pages, the first occurrence
// kept, in order. Every caller in lib selects `id` (the FIX4 notes list
// them). A row without an `id` is kept as it comes, exactly as before: two
// different rows can be identical in the columns a read selects (two sets of
// 20 kg x 10), so a read that does not select `id` is not de-duplicated (the
// rule `_samePage` already follows, M23 review C08H P1-1). A row deleted
// between two pages can still be skipped: that needs keyset paging
// (optional, as REVIEW_W6b N2).
//
// MOCKED: a PostgREST answering `offset`/`limit` over one table, at most
// [postgrestMaxRows] rows a request (m24_i3_f6_read_all_rows_before_next_page
// _test's), with a hook that changes the table between two requests.
// HOW TO SEE IT FAIL: read_all_rows.dart from
// cplus-run/mission25/impl/FIX4/before/ (logs/DI-03_before.log).

class _Server extends http.BaseClient {
  List<Map<String, Object?>> rows = [];
  final offsets = <int>[];

  /// Runs before a request is answered, given how many came before it.
  void Function(int request)? before;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final q = request.url.queryParameters;
    final offset = int.tryParse(q['offset'] ?? '') ?? 0;
    final limit = int.tryParse(q['limit'] ?? '') ?? postgrestMaxRows;
    before?.call(offsets.length);
    offsets.add(offset);
    final page = rows
        .skip(offset)
        .take(limit < postgrestMaxRows ? limit : postgrestMaxRows)
        .toList();
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(page))), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

void main() {
  final server = _Server();
  final db = PostgrestClient('http://127.0.0.1:1/rest/v1', httpClient: server);

  // Newest first: a new row goes to the front.
  PostgrestTransformBuilder<PostgrestList> newestFirst() => db
      .from('event_registrations')
      .select('id, registered_at')
      .order('registered_at')
      .order('id');

  String id(int i) => 'r-${i.toString().padLeft(6, '0')}';

  setUp(() {
    server
      ..rows = [
        for (var i = 2500; i > 0; i--) {'id': id(i), 'registered_at': 't$i'},
      ]
      ..offsets.clear()
      ..before = null;
  });

  test('THE defect: a row inserted ahead between two pages is not read twice',
      () async {
    server.before = (n) {
      if (n == 1) {
        server.rows.insert(0, {'id': id(9999), 'registered_at': 't9999'});
      }
    };
    final rows = await readAllRows(newestFirst);
    expect(server.offsets, [0, 1000, 2000], reason: 'premise: three pages');
    final ids = [for (final r in rows) r['id']];
    expect(ids.toSet(), hasLength(ids.length),
        reason: 'THE defect: the row at the end of page 1 came back first on '
            'page 2 as well');
    expect(ids, hasLength(2500),
        reason: 'every row there when the read began, once (the new one is '
            'ahead of the read: not in it, as before)');
    expect(ids.first, id(2500));
    expect(ids.last, id(1));
    expect(ids, orderedEquals([for (var i = 2500; i > 0; i--) id(i)]),
        reason: 'first occurrence kept, in the order read');
  });

  test('two rows inserted ahead: still each row once, in order', () async {
    server.before = (n) {
      if (n == 1) {
        server.rows
          ..insert(0, {'id': id(9998), 'registered_at': 't9998'})
          ..insert(0, {'id': id(9999), 'registered_at': 't9999'});
      }
      if (n == 2) {
        server.rows.insert(0, {'id': id(9997), 'registered_at': 't9997'});
      }
    };
    final ids = [for (final r in await readAllRows(newestFirst)) r['id']];
    expect(ids, orderedEquals([for (var i = 2500; i > 0; i--) id(i)]));
  });

  test(
      'a read that does not select `id` is kept as it comes (as before): '
      'equal rows are different rows', () async {
    // Two sets of 20 kg x 10 at the page boundary, and nothing changes
    // between the pages.
    server.rows = [
      for (var i = 0; i < 1500; i++) {'weight_kg': 20, 'reps': 10},
    ];
    final rows = await readAllRows(() => db
        .from('workout_set_logs')
        .select('weight_kg, reps')
        .order('id', ascending: true));
    expect(rows, hasLength(1500),
        reason: 'no `id`: nothing is taken for a repeat');
  });

  test(
      'a read without `id` and a row inserted ahead: as before, the moved '
      'row comes twice (not de-duplicated without an id)', () async {
    server.rows = [
      for (var i = 1500; i > 0; i--) {'n': i},
    ];
    server.before = (n) {
      if (n == 1) server.rows.insert(0, {'n': 9999});
    };
    final rows = await readAllRows(() => db.from('t').select('n').order('n'));
    expect(rows, hasLength(1501));
  });

  test('control: nothing changes between pages — every row once', () async {
    final rows = await readAllRows(newestFirst);
    expect(rows, hasLength(2500));
    expect(server.offsets, [0, 1000, 2000]);
  });

  test('control: a single short page is returned as it is', () async {
    server.rows = server.rows.take(10).toList();
    final rows = await readAllRows(newestFirst);
    expect(rows, hasLength(10));
    expect(server.offsets, [0]);
  });

  test(
      'control: a server answering the same full page again still fails the '
      'read (the repeat guard is unchanged)', () async {
    server.rows = [
      for (var i = 0; i < 1000; i++) {'id': id(i)},
    ];
    // Every offset answered with the first page (a proxy dropping `offset`).
    final proxy = _Server()..rows = server.rows;
    final dropped = PostgrestClient('http://127.0.0.1:1/rest/v1',
        httpClient: _DropOffset(proxy));
    await expectLater(
        readAllRows(() => dropped.from('t').select('id').order('id')),
        throwsA(isA<StateError>()));
  });
}

/// Answers every request as if it had no `offset`.
class _DropOffset extends http.BaseClient {
  _DropOffset(this.inner);
  final _Server inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final q = Map<String, String>.from(request.url.queryParameters)
      ..remove('offset');
    final r =
        http.Request(request.method, request.url.replace(queryParameters: q))
          ..headers.addAll(request.headers);
    return inner.send(r);
  }
}
