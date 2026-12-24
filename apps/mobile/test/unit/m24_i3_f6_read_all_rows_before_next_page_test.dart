import 'dart:convert';

import 'package:circle_fitness/core/utils/read_all_rows.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 24 · Item 3 · batch FIKD · M22-C08-F6: `readAllRows` takes an
// optional `beforeNextPage`, as `readFirstPerKey` does: it runs before each
// page after the first and may throw to stop the read (the compliance roster
// passes its owner check). Without it, the read is what it was.
//
// MOCKED: a PostgREST answering `offset`/`limit` over one table, at most
// [postgrestMaxRows] rows a request.
// HOW TO SEE IT FAIL: read_all_rows.dart from
// cplus-run/mission24/impl/I3_FIKD/before/ (the parameter does not exist).

class _Server extends http.BaseClient {
  List<Map<String, Object?>> rows = [];
  final offsets = <int>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final q = request.url.queryParameters;
    final offset = int.tryParse(q['offset'] ?? '') ?? 0;
    final limit = int.tryParse(q['limit'] ?? '') ?? postgrestMaxRows;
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

  PostgrestTransformBuilder<PostgrestList> query() =>
      db.from('t').select('id').order('id', ascending: true);

  void table(int n) => server
    ..rows = [
      for (var i = 0; i < n; i++) {'id': 't-${i.toString().padLeft(6, '0')}'},
    ]
    ..offsets.clear();

  test('without it: every page, as before', () async {
    table(2500);
    final rows = await readAllRows(query);
    expect(rows, hasLength(2500));
    expect(server.offsets, [0, 1000, 2000]);
  });

  test('it runs before every page after the first, and only then', () async {
    table(2500);
    final calls = <int>[];
    final rows = await readAllRows(query,
        beforeNextPage: () => calls.add(server.offsets.length));
    expect(rows, hasLength(2500));
    expect(calls, [1, 2],
        reason: 'once page 1 was answered, and once page 2 was');
    expect(server.offsets, [0, 1000, 2000]);
  });

  test('a single short page: it never runs', () async {
    table(10);
    var calls = 0;
    expect(
        await readAllRows(query, beforeNextPage: () => calls++), hasLength(10));
    expect(calls, 0);
  });

  test('a check that throws stops the read before the next page', () async {
    table(2500);
    await expectLater(
        readAllRows(query,
            beforeNextPage: () => throw StateError('the account changed')),
        throwsA(isA<StateError>()));
    expect(server.offsets, [0], reason: 'no page goes out after the check');
  });
}
