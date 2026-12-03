import 'dart:convert';

import 'package:circle_fitness/features/messaging/data/messaging_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// C-APP-12 · A thread was read oldest first in one request. PostgREST answers
// at most `max_rows` (1000 on Supabase) rows and says nothing when it stops, so
// past 1000 messages the chat opened on the first 1000 ever sent: the coach's
// latest replies, and everything else said since, never reached the screen.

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

/// 1205 messages; `order=sent_at.asc|desc` and `limit` applied, and no answer
/// longer than 1000 rows (max_rows).
class _Server extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final q = request.url.queryParameters;
    final start = DateTime.utc(2026, 1, 1);
    var rows = [
      for (var i = 0; i < 1205; i++)
        {
          'id': 'm$i',
          'conversation_id': 'conv-1',
          'content': 'message $i',
          'sent_at': start.add(Duration(minutes: i)).toIso8601String(),
        }
    ];
    if ((q['order'] ?? '').contains('desc')) rows = rows.reversed.toList();
    final limit = int.tryParse(q['limit'] ?? '') ?? rows.length;
    rows = rows.take(limit).take(1000).toList();
    return http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(rows))), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _Server(),
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  test('a long thread opens on its latest message, oldest of them first', () async {
    final msgs = await MessagingService().getMessages('conv-1');
    expect(msgs.last['content'], 'message 1204',
        reason: 'THE defect: the newest message read was number 999');
    expect(msgs.first['content'], 'message 205');
    final times = [for (final m in msgs) m['sent_at'] as String];
    expect(times, [...times]..sort(), reason: 'drawn oldest first');
  });
}
