import 'dart:convert';

import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 25 · W4 · PS-I4-13 (REVIEW_I4_PAGINATION_STORAGE I4-13): the Content
// Center's "N exercises" and its per-field completeness are counted from one
// read of the whole `exercises` library. PostgREST answers at most 1000 rows
// to one request (`max_rows`), without an error: from the 1001st exercise on
// (about 621 today) every figure is computed from an arbitrary 1000 of them.
//
// Now the library is read a page at a time (`readAllRows`), with `id`
// selected and ordered last, as every other paged read.
//
// The fake answers `exercises` as PostgREST does: at most 1000 rows, from the
// requested offset, in `id` order when it is asked for. MOCKED.
// HOW TO SEE IT FAIL: custom_exercise_service.dart from
// cplus-run/mission25/impl/W4/before/ (logs/PS-I4-13_before.log).

const _uid = '00000000-0000-4000-8000-0000000a4513';
const _maxRows = 1000;

class _Library extends RowCheckingPostgrest {
  _Library() : super(_uid);

  /// The library, in insertion order (the server's own order).
  final rows = <Map<String, dynamic>>[];

  /// Each `exercises` read's query.
  final queries = <Map<String, String>>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    if (request.method == 'GET' && u.path.endsWith('/rest/v1/exercises')) {
      final q = u.queryParameters;
      queries.add(q);
      var all = List.of(rows);
      if ((q['order'] ?? '').startsWith('id')) {
        all.sort((a, b) => (a['id'] as String).compareTo(b['id'] as String));
      }
      final offset = int.tryParse(q['offset'] ?? '') ?? 0;
      final limit = int.tryParse(q['limit'] ?? '') ?? _maxRows;
      final page = all
          .skip(offset)
          .take(limit < _maxRows ? limit : _maxRows)
          .map((r) => {
                for (final c in (q['select'] ?? '').split(','))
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

Map<String, dynamic> _exercise(int i, {required bool image}) => {
      'id': 'ex-${i.toString().padLeft(5, '0')}',
      'image_url': image ? 'https://x/$i.jpg' : null,
      'instructions': ['Stand tall'],
      'coaching_cues': <String>[],
      'common_mistakes': <String>[],
      'beginner_modification': null,
      'advanced_progression': null,
      'alternatives': <String>[],
      'video_variants': <Object>[],
      'video_assets': null,
      'muscle_group': 'Chest',
      'equipment': 'Barbell',
    };

void main() {
  final server = _Library();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.rows.clear();
    server.queries.clear();
  });

  test('1,050 exercises: the total and each field count every one', () async {
    // The last 50 (past the first page) are the only ones with an image.
    for (var i = 0; i < 1050; i++) {
      server.rows.add(_exercise(i, image: i >= 1000));
    }
    final stats = await CustomExerciseService().exerciseContentStats();
    expect(server.queries.first['select'], contains('image_url'),
        reason: 'premise: the library was read');
    expect(stats.total, 1050,
        reason: 'THE defect: one read stops at PostgREST\'s 1000 rows');
    expect(stats.filled['image_url'], 50,
        reason: 'the 50 with an image are all past the first 1000');
    expect(stats.filled['instructions'], 1050);
    expect(server.queries.map((q) => q['offset']), ['0', '1000'],
        reason: 'a page at a time');
    for (final q in server.queries) {
      expect(q['select']!.split(','), contains('id'),
          reason: 'the id is read, for the repeated-page guard');
      expect(q['order'], startsWith('id'),
          reason: 'ordered by a unique key last, so pages never overlap');
    }
  });

  // M26 · W5 · M25-TIA-16 (e): a PIN, not a control: it fails on BASE (one
  // read of 1,000 rows asks no second page), so it pins the paged read's
  // stopping rule rather than showing what was already right.
  test('pin: exactly 1,000 — one more page is asked, and it is empty',
      () async {
    for (var i = 0; i < 1000; i++) {
      server.rows.add(_exercise(i, image: i.isEven));
    }
    final stats = await CustomExerciseService().exerciseContentStats();
    expect(stats.total, 1000);
    expect(stats.filled['image_url'], 500);
    expect(server.queries, hasLength(2));
  });

  test('control: a small library is one read, counted as before', () async {
    for (var i = 0; i < 3; i++) {
      server.rows.add(_exercise(i, image: i == 0));
    }
    final stats = await CustomExerciseService().exerciseContentStats();
    expect(stats.total, 3);
    expect(stats.filled['image_url'], 1);
    expect(stats.filled['ai_ready'], 0, reason: 'no coaching cues');
    expect(stats.filled['video'], 0);
    expect(server.queries, hasLength(1));
  });
}
