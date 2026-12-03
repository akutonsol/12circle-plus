import 'dart:convert';

import 'package:circle_fitness/features/community/data/community_service.dart';
import 'package:circle_fitness/features/community/data/live_community_service.dart';
import 'package:circle_fitness/features/community/domain/community_provider.dart';
import 'package:circle_fitness/features/coach/data/score_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// N5 (core follow-ups 2026-12-03): the community feed was the newest 30 posts
// and nothing older could be reached, and the comments of those posts came back
// in ONE read -- which the hosted project's 1000-row cap cuts short without an
// error, so a busy thread silently lost its later comments. The feed is paged
// by a cursor now ("Load more posts", like Workout History's "Show older
// sessions"), and each page's reactions and comments are read for that page's
// posts, in chunks.

const _uid = '00000000-0000-4000-8000-0000000f0115';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

/// The token is read, never verified client-side.
String _jwt() {
  final exp = DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/ 1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({'sub': _uid, 'role': 'authenticated', 'exp': exp, 'aud': 'authenticated'})}.'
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
          'id': _uid,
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

/// Answers like PostgREST for the reads under test: `eq.` / `in.(...)`
/// filters, the feed cursor's `or=(created_at.lt.X,and(created_at.eq.X,id.lt.Y))`,
/// multi-column `order=`, `offset` / `limit`, the hosted project's 1000-row cap
/// per read (cut short silently, as max_rows does), and a single-object read
/// (`maybeSingle`) that matches several rows answered 406, as PostgREST does.
class _Server extends http.BaseClient {
  final tables = <String, List<Map<String, Object?>>>{};
  final requests = <Uri>[];
  static const maxRows = 1000;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request.url);
    final table = request.url.pathSegments.last;
    final q = request.url.queryParameters;
    var rows = [...?tables[table]];
    for (final e in q.entries) {
      final v = e.value;
      if (v.startsWith('eq.')) {
        rows = rows.where((r) => '${r[e.key]}' == v.substring(3)).toList();
      } else if (v.startsWith('in.(')) {
        final set = v.substring(4, v.length - 1).split(',').map((s) => s.replaceAll('"', '')).toSet();
        rows = rows.where((r) => set.contains('${r[e.key]}')).toList();
      }
    }
    final or = q['or'];
    if (or != null) {
      final m = RegExp(r'^\(created_at\.lt\.(.+?),and\(created_at\.eq\.(.+?),id\.lt\.(.+?)\)\)$').firstMatch(or);
      if (m == null) throw StateError('unexpected or=$or');
      final at = DateTime.parse(m.group(1)!);
      final id = m.group(3)!;
      rows = rows.where((r) {
        final c = DateTime.parse('${r['created_at']}');
        return c.isBefore(at) || (c.isAtSameMomentAs(at) && '${r['id']}'.compareTo(id) < 0);
      }).toList();
    }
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
    final limit = int.tryParse(q['limit'] ?? '') ?? maxRows;
    rows = rows.skip(offset).take(limit < maxRows ? limit : maxRows).toList();
    final single = request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    if (single) {
      if (rows.length > 1) {
        return _json({'code': 'PGRST116', 'message': 'JSON object requested, multiple (or no) rows returned',
            'details': 'The result contains ${rows.length} rows', 'hint': null}, request, status: 406);
      }
      return _json(rows.isEmpty ? null : rows.single, request);
    }
    return _json(rows, request);
  }

  http.StreamedResponse _json(Object? body, http.BaseRequest r, {int status = 200}) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

final _server = _Server();

void _initSupabase() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });
}

String _at(int minute) =>
    DateTime.utc(2026, 11, 1).add(Duration(minutes: minute)).toIso8601String();

void _seed({int posts = 70, int commentsOnNewest = 0}) {
  _server.tables['community_posts'] = [
    for (var i = 0; i < posts; i++)
      {'id': 'p${i.toString().padLeft(3, '0')}', 'user_id': 'u1', 'content': 'post $i',
       'post_type': 'general', 'created_at': _at(i ~/ 2), // pairs share a timestamp
       'public_profiles': {'first_name': 'Ana'}},
  ];
  _server.tables['post_reactions'] = [];
  final newest = _server.tables['community_posts']!.last['id'];
  _server.tables['post_comments'] = [
    for (var i = 0; i < commentsOnNewest; i++)
      {'id': 'c${i.toString().padLeft(5, '0')}', 'post_id': newest, 'user_id': 'u2',
       'content': 'comment $i', 'created_at': _at(10000 + i), 'public_profiles': {'first_name': 'Bo'}},
  ];
}

void main() {
  _initSupabase();

  test('the feed reads a page, and the next page continues it: no post skipped or repeated', () async {
    _seed();
    final svc = LiveCommunityService();
    final first = await svc.getPosts();
    expect(first.length, communityFeedPageSize);
    expect(first.first.id, 'p069', reason: 'newest first');
    final seen = <String>[...first.map((p) => p.id)];
    var page = first;
    while (page.length == communityFeedPageSize) {
      page = await svc.getPosts(before: page.last);
      seen.addAll(page.map((p) => p.id));
    }
    expect(seen.length, 70, reason: 'THE defect: post 31 and everything older could never be reached');
    expect(seen.toSet().length, 70, reason: 'posts sharing a timestamp are neither skipped nor repeated');
    expect(seen, [for (var i = 69; i >= 0; i--) 'p${i.toString().padLeft(3, '0')}']);
  });

  test("a page's comments all arrive, past the server's 1000-row cap, in conversation order", () async {
    _seed(posts: 3, commentsOnNewest: 1205);
    final posts = await LiveCommunityService().getPosts();
    final thread = posts.first.comments;
    expect(thread.length, 1205,
        reason: 'THE defect: one read of every comment was cut at 1000 rows without an error');
    expect(thread.first.content, 'comment 0');
    expect(thread.last.content, 'comment 1204');
  });

  test('the feed notifier loads the next page below the first, then says there is no more', () async {
    _seed();
    final n = PostNotifier(LiveCommunityService(), CommunityService(), ScoreService());
    addTearDown(n.dispose);
    for (var i = 0; i < 50 && !n.state.hasValue; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(n.state.valueOrNull!.length, communityFeedPageSize);
    expect(n.hasMore, isTrue);
    await n.loadMore();
    expect(n.state.valueOrNull!.length, 2 * communityFeedPageSize);
    expect(n.hasMore, isTrue);
    await n.loadMore();
    expect(n.state.valueOrNull!.length, 70);
    expect(n.hasMore, isFalse, reason: 'a short page is the end of the feed');
    expect(n.state.valueOrNull!.map((p) => p.id).toSet().length, 70);
  });
}
