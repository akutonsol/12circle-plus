import 'dart:convert';

import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// C-APP-09 · The workout's library lookups (`findVideoForName` for the
// Exercise Guide's video, `metaForName` for the set tracker's RPE flag)
// matched `%name%` and took the first row, unordered. "Squat" is part of 40
// seeded names: the guide for "Squat" could play Front Squat's form video.

class _MemoryStore extends GotrueAsyncStorage {
  final Map<String, String> _m = {};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

/// LIKE, as Postgres reads a pattern: `%`/`*` any run, `_` one character,
/// a backslash makes the next character literal.
RegExp _like(String pattern) {
  final b = StringBuffer('^');
  for (var i = 0; i < pattern.length; i++) {
    final ch = pattern[i];
    if (ch == r'\' && i + 1 < pattern.length) {
      b.write(RegExp.escape(pattern[++i]));
    } else if (ch == '%' || ch == '*') {
      b.write('.*');
    } else if (ch == '_') {
      b.write('.');
    } else {
      b.write(RegExp.escape(ch));
    }
  }
  return RegExp('${b.toString()}\$', caseSensitive: false);
}

/// `custom_exercises` in stored order, `name=ilike.` and `limit` applied.
class _Server extends http.BaseClient {
  List<Map<String, Object?>> rows = [];
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final q = request.url.queryParameters;
    var out = rows;
    final like = q['name'];
    if (like != null && like.startsWith('ilike.')) {
      final re = _like(like.substring(6));
      out = [for (final r in out) if (re.hasMatch(r['name'] as String)) r];
    }
    final limit = int.tryParse(q['limit'] ?? '');
    if (limit != null) out = out.take(limit).toList();
    return http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(out))), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

final _server = _Server();

Map<String, Object?> _ex(String name, {String? video, bool rpe = true}) => {
      'name': name,
      'video_variants': [if (video != null) {'url': video}],
      'supports_rpe_tracking': rpe,
      'supports_pr_tracking': true,
    };

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _server,
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  test("the guide for 'Squat' does not play Front Squat's video", () async {
    _server.rows = [_ex('Front Squat', video: 'https://v/front-squat.mp4')];
    expect(await CustomExerciseService().findVideoForName('Squat'), isNull,
        reason: "THE defect: '%Squat%' matched Front Squat");
  });

  test("'Squat' plays its own video, whatever the case", () async {
    _server.rows = [
      _ex('Front Squat', video: 'https://v/front-squat.mp4'),
      _ex('squat', video: 'https://v/squat.mp4'),
    ];
    expect(await CustomExerciseService().findVideoForName('Squat'),
        'https://v/squat.mp4');
  });

  test("the set tracker takes 'Plank''s own flags, not Side Plank's", () async {
    _server.rows = [_ex('Side Plank', rpe: false), _ex('Plank')];
    expect((await CustomExerciseService().metaForName('Plank')).rpe, isTrue);
  });

  test('a wildcard in a name is a character, not a wildcard', () {
    expect(CustomExerciseService.exactNamePattern(' 90_90 Hip 100% '),
        r'90\_90 Hip 100\%');
  });
}
