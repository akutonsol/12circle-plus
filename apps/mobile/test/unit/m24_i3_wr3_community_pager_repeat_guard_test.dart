import 'dart:convert';

import 'package:circle_fitness/features/community/data/live_community_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 24 · Item 3 · batch FIKD · REVIEW_W W-R3 (community half).
//
// LiveCommunityService read the feed's reactions and comments, and the
// groups' memberships, with a pager of its own (`_readAll`): the next 1000
// rows until a page came back short. It had none of readAllRows' guard
// against a server that does not honour the requested range (a proxy or a
// cache dropping `offset`): every page was the same full page again, and the
// read never ended, growing without bound. They now page through
// readAllRows, whose repeated-page guard needs each row's `id`, so the
// memberships read now selects it (the reactions and comments reads select
// `*`, which carries it). A correct server's answers are read and shown as
// before.
//
// MOCKED: an in-memory PostgREST (filters `in.`/`eq.`, order, offset, limit,
// at most 1000 rows a request; a plain column list in `select` is projected,
// as PostgREST does) that can ignore `offset` for a table, and stops a read
// itself after [_Server.pageCap] requests of one table.
// HOW TO SEE IT FAIL: live_community_service.dart from
// cplus-run/mission24/impl/I3_FIKD/before/.

const _maxRows = 1000;
const _me = '00000000-0000-4000-8000-0000000c0a11';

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
  final tables = <String, List<Map<String, Object?>>>{};
  final asked = <String, List<Map<String, String>>>{};

  /// Tables whose requests are answered as if `offset` were 0.
  final ignoreOffset = <String>{};

  /// The fake's own stop: no read may ask one table more than this.
  static const pageCap = 25;

  void clear() {
    tables.clear();
    asked.clear();
    ignoreOffset.clear();
  }

  static bool _match(Map<String, Object?> row, String col, String cond) {
    final v = '${row[col]}';
    if (cond.startsWith('eq.')) return v == cond.substring(3);
    if (cond.startsWith('in.(')) {
      return cond
          .substring(4, cond.length - 1)
          .split(',')
          .map((e) => e.replaceAll('"', ''))
          .contains(v);
    }
    throw UnsupportedError('fake PostgREST: $col=$cond');
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final table = path.split('/').last;
    final q = request.url.queryParameters;
    if (!path.contains('/rest/v1/')) return _json({}, request);
    (asked[table] ??= []).add(q);
    if (asked[table]!.length > pageCap) {
      throw StateError('fake: $table asked more than $pageCap times');
    }
    var rows = [...?tables[table]];
    for (final e in q.entries) {
      if (const {'select', 'order', 'offset', 'limit'}.contains(e.key)) {
        continue;
      }
      rows = rows.where((r) => _match(r, e.key, e.value)).toList();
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
    final offset =
        ignoreOffset.contains(table) ? 0 : int.tryParse(q['offset'] ?? '') ?? 0;
    final limit = int.tryParse(q['limit'] ?? '') ?? _maxRows;
    rows = rows.skip(offset).take(limit < _maxRows ? limit : _maxRows).toList();
    // A plain column list is projected, as PostgREST does. `*` (with or
    // without an embedded resource) returns every column, and the fixture
    // rows carry their embedded resource already.
    final select = q['select'];
    if (select != null && !select.contains('*')) {
      final cols = [for (final c in select.split(',')) c.trim()];
      if (!cols.every(RegExp(r'^\w+$').hasMatch)) {
        throw UnsupportedError('fake PostgREST: select=$select');
      }
      rows = [
        for (final r in rows)
          {
            for (final c in cols)
              if (r.containsKey(c)) c: r[c]
          },
      ];
    }
    return _json(rows, request);
  }

  http.StreamedResponse _json(Object? body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

String _id(String prefix, int n) => '$prefix-${n.toString().padLeft(6, '0')}';

String _user(int n) =>
    '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';

Map<String, Object?> _profile(String first) =>
    {'id': 'x', 'first_name': first, 'last_name': 'L', 'role': 'client'};

void main() {
  final server = _Server();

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

  setUp(server.clear);

  /// Three groups; [n] memberships spread over them, mine in g2 only.
  void groups(int n) {
    server.tables['community_groups'] = [
      for (final g in ['g1', 'g2', 'g3'])
        {'id': g, 'name': 'Group $g', 'description': '', 'emoji': null},
    ];
    server.tables['community_group_members'] = [
      for (var i = 0; i < n; i++)
        {
          'id': _id('gm', i),
          'group_id': ['g1', 'g2', 'g3'][i % 3],
          'user_id': i == 4 ? _me : _user(i),
        },
    ];
  }

  /// Two posts; [reactions] and [comments] spread over them.
  void posts({int reactions = 0, int comments = 0}) {
    server.tables['community_posts'] = [
      for (final (id, at) in [
        ('p1', '2026-12-09T10:00:00Z'),
        ('p2', '2026-12-08T10:00:00Z'),
      ])
        {
          'id': id,
          'user_id': _user(1),
          'content': 'post $id',
          'post_type': 'general',
          'image_urls': <String>[],
          'created_at': at,
          'moderation_state': 'visible',
          'public_profiles': _profile('Ana'),
        },
    ];
    server.tables['post_reactions'] = [
      for (var i = 0; i < reactions; i++)
        {
          'id': _id('r', i),
          'post_id': i.isEven ? 'p1' : 'p2',
          'user_id': i == 6 ? _me : _user(i),
          'reaction_type': 'like',
        },
    ];
    server.tables['post_comments'] = [
      for (var i = 0; i < comments; i++)
        {
          'id': _id('c', i),
          'post_id': i % 3 == 0 ? 'p2' : 'p1',
          'user_id': _user(i),
          'content': 'comment $i',
          'created_at': DateTime.utc(2026, 12, 1)
              .add(Duration(minutes: i))
              .toIso8601String(),
          'public_profiles': {'first_name': 'C', 'last_name': '$i'},
        },
    ];
  }

  Future<Object?> thrownBy(Future<Object?> Function() read) async {
    try {
      await read();
    } catch (e) {
      return e;
    }
    return null;
  }

  group('a server that answers every page as the first', () {
    test('groups: the memberships read stops at the repeat', () async {
      groups(1500);
      server.ignoreOffset.add('community_group_members');
      final thrown = await thrownBy(LiveCommunityService().getGroups);
      expect('$thrown', contains('did not advance'),
          reason: 'THE defect: the same 1000 memberships came back for every '
              'offset and were asked for again, without end (stopped only by '
              'the fake at ${_Server.pageCap} requests)');
      expect(server.asked['community_group_members'], hasLength(2),
          reason: 'stopped at the first repeat');
    });

    test('the feed: the reactions read stops at the repeat', () async {
      posts(reactions: 1500);
      server.ignoreOffset.add('post_reactions');
      final thrown = await thrownBy(LiveCommunityService().getPosts);
      expect('$thrown', contains('did not advance'), reason: 'THE defect');
      expect(server.asked['post_reactions'], hasLength(2));
      expect(server.asked['post_comments'], isNull,
          reason: 'the feed read failed there');
    });

    test('the feed: the comments read stops at the repeat', () async {
      posts(comments: 1500);
      server.ignoreOffset.add('post_comments');
      final thrown = await thrownBy(LiveCommunityService().getPosts);
      expect('$thrown', contains('did not advance'), reason: 'THE defect');
      expect(server.asked['post_comments'], hasLength(2));
    });
  });

  group('control: a correct server is read to the end, as before', () {
    test('groups: 2,500 memberships, every one counted, in 3 requests',
        () async {
      groups(2500);
      final got = await LiveCommunityService().getGroups();
      expect({for (final g in got) g.id: g.memberCount},
          {'g1': 834, 'g2': 833, 'g3': 833});
      expect({for (final g in got) g.id: g.isJoined},
          {'g1': false, 'g2': true, 'g3': false});
      expect(got.map((g) => g.name), ['Group g1', 'Group g2', 'Group g3']);
      final asked = server.asked['community_group_members']!;
      expect(asked.map((q) => q['offset']), ['0', '1000', '2000']);
      expect(asked.first['order'], startsWith('id.asc'));
    });

    test('the feed: 2,100 reactions and 1,200 comments, each on its post',
        () async {
      posts(reactions: 2100, comments: 1200);
      final got = await LiveCommunityService().getPosts();
      expect(got.map((p) => p.id), ['p1', 'p2']);
      expect(got.map((p) => p.reactions.length), [1050, 1050]);
      expect(got.map((p) => p.isLiked), [true, false],
          reason: 'my like (r-000006) is on p1');
      expect(got.map((p) => p.comments.length), [800, 400]);
      final first = got.first.comments;
      expect(first.first.content, 'comment 1', reason: 'oldest first');
      expect(first.last.content, 'comment 1199');
      expect(server.asked['post_reactions'], hasLength(3));
      expect(server.asked['post_comments'], hasLength(2));
    });
  });
}
