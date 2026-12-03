import 'dart:convert';

import 'package:circle_fitness/features/community/data/live_community_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// C-APP-11 · A post's comments were read with a bare `.order('created_at')`.
// postgrest-dart orders DESCENDING when `ascending` is omitted (unlike the JS
// client), so the thread -- drawn top to bottom above "Write a comment..." --
// read newest first: every reply appeared above what it answered.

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

/// Each table's rows, with `order=col.asc|desc` applied as PostgREST does.
class _Server extends http.BaseClient {
  final tables = <String, List<Map<String, Object?>>>{
    'community_posts': [
      {'id': 'p1', 'user_id': 'u1', 'content': 'Squat day', 'post_type': 'general',
       'created_at': '2026-11-28T08:00:00+00:00', 'public_profiles': {'first_name': 'Ana'}},
    ],
    'post_reactions': [],
    'post_comments': [
      {'id': 'c2', 'post_id': 'p1', 'user_id': 'u3', 'content': 'Same here!',
       'created_at': '2026-11-28T09:05:00+00:00', 'public_profiles': {'first_name': 'Cy'}},
      {'id': 'c1', 'post_id': 'p1', 'user_id': 'u2', 'content': 'Legs are toast',
       'created_at': '2026-11-28T09:00:00+00:00', 'public_profiles': {'first_name': 'Bo'}},
    ],
  };

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final rows = [...?tables[request.url.pathSegments.last]];
    final order = request.url.queryParameters['order'];
    if (order != null) {
      final parts = order.split('.');
      final desc = parts.contains('desc');
      rows.sort((a, b) {
        final c = '${a[parts.first]}'.compareTo('${b[parts.first]}');
        return desc ? -c : c;
      });
    }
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

  test("a post's comments read oldest first, as a conversation", () async {
    final posts = await LiveCommunityService().getPosts();
    expect(posts.single.comments.map((c) => c.content),
        ['Legs are toast', 'Same here!'],
        reason: 'THE defect: the reply was drawn above what it answered');
  });
}
