import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/messaging/data/messaging_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// M22 · D-03 (M21 area D, P3). Opening a chat, and every live emission that
// carried an unread message, ran `markAsRead`: an UPDATE of EVERY message the
// other person ever sent in the thread, read or not, to is_read = true. Same
// end state, but a long thread rewrote up to its whole history on every open
// — each write a realtime event back to both parties' open chats.
//
// It now updates only the other person's UNREAD messages. Nothing else
// changes: who may mark (003's "recipients can mark messages read" policy),
// what is marked read, and the error handling (reported, not thrown).
// There is no UPDATE trigger on messages (004/223 triggers are AFTER INSERT).
//
// The fake server applies the PATCH's filters to an in-memory table and
// counts the rows it wrote.
//
// HOW TO SEE IT FAIL: messaging_service.dart from
// cplus-run/mission22/before_copies/fix5_D03/.

const _me = '00000000-0000-4000-8000-0000000d03aa';
const _them = '00000000-0000-4000-8000-0000000d03bb';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': _me,
        'role': 'authenticated',
        'exp': exp,
        'aud': 'authenticated'
      })}.'
      'not-verified-client-side';
}

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => jsonEncode({
        'access_token': _jwt(),
        'token_type': 'bearer',
        'expires_in': 315360000,
        'refresh_token': 'test-refresh',
        'user': {
          'id': _me,
          'app_metadata': {},
          'user_metadata': {},
          'aud': 'authenticated',
          'created_at': '2026-01-01T00:00:00Z',
        },
      });
  @override
  Future<bool> hasAccessToken() async => true;
  @override
  Future<void> persistSession(String persistSessionString) async {}
  @override
  Future<void> removePersistedSession() async {}
}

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

class _Server extends http.BaseClient {
  List<Map<String, Object?>> messages = [];
  final written = <String>[];
  final patches = <Map<String, String>>[];
  bool fail = false;

  static bool _match(Map<String, Object?> row, String col, String cond) {
    final v = '${row[col]}';
    if (cond.startsWith('eq.')) return v == cond.substring(3);
    if (cond.startsWith('neq.')) return v != cond.substring(4);
    throw UnsupportedError('fake: $col=$cond');
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final q = request.url.queryParameters;
    if (request.method == 'PATCH' && request.url.path.endsWith('/messages')) {
      patches.add(q);
      if (fail) {
        return http.StreamedResponse(
            Stream.value(utf8.encode('{"message":"boom"}')), 500,
            request: request, headers: {'content-type': 'application/json'});
      }
      final body =
          jsonDecode(await (request as http.Request).finalize().bytesToString())
              as Map;
      for (final row in messages) {
        final hit = q.entries
            .where((e) => e.key != 'select')
            .every((e) => _match(row, e.key, e.value));
        if (!hit) continue;
        row.addAll(body.cast<String, Object?>());
        written.add(row['id'] as String);
      }
    }
    return http.StreamedResponse(Stream.value(utf8.encode('[]')), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

Map<String, Object?> _msg(String id, String from, bool read,
        {String conv = 'c1'}) =>
    {'id': id, 'conversation_id': conv, 'sender_id': from, 'is_read': read};

void main() {
  final server = _Server();
  late List<AppFailure> failures;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  setUp(() {
    server
      ..messages = []
      ..written.clear()
      ..patches.clear()
      ..fail = false;
    failures = [];
    setFailureSink(failures.add);
  });
  tearDown(resetFailureSink);

  test('only the other person\'s unread messages are written', () async {
    server.messages = [
      for (var i = 0; i < 50; i++) _msg('old$i', _them, true),
      _msg('new1', _them, false),
      _msg('new2', _them, false),
      _msg('mine', _me, false),
      _msg('other-thread', _them, false, conv: 'c2'),
    ];
    await MessagingService().markAsRead('c1');
    expect(server.written, unorderedEquals(['new1', 'new2']),
        reason: 'THE defect: all 52 of their messages in the thread were '
            'rewritten, 50 of them already read');
    expect(server.patches.single['is_read'], 'eq.false');
  });

  test('the end state is as before', () async {
    server.messages = [
      _msg('a', _them, true),
      _msg('b', _them, false),
      _msg('mine', _me, false),
      _msg('x', _them, false, conv: 'c2'),
    ];
    await MessagingService().markAsRead('c1');
    final read = {for (final m in server.messages) m['id']: m['is_read']};
    expect(read, {'a': true, 'b': true, 'mine': false, 'x': false},
        reason: 'their messages in this thread read; mine and other threads '
            'untouched');
    expect(server.patches.single['conversation_id'], 'eq.c1');
    expect(server.patches.single['sender_id'], 'neq.$_me');
  });

  test('nothing unread, nothing written', () async {
    server.messages = [_msg('a', _them, true), _msg('b', _them, true)];
    await MessagingService().markAsRead('c1');
    expect(server.written, isEmpty);
  });

  test('control: a failed write is reported, not thrown', () async {
    server
      ..messages = [_msg('b', _them, false)]
      ..fail = true;
    await MessagingService().markAsRead('c1');
    expect(failures, hasLength(1));
    expect(failures.single.origin, 'MessagingService.markAsRead');
  });
}
