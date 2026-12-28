import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/community/data/live_community_service.dart';
import 'package:circle_fitness/features/community/data/models/post_model.dart';
import 'package:circle_fitness/features/community/domain/community_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// M33 · PK-2 (survey S1 items D1, D2).
//
// D1 · toggleReaction applied a RELATIVE toggle once the write answered. A
//      feed re-read that ran after the write committed but answered before
//      the write did already showed the new state; the toggle then flipped it
//      to the opposite of what the server holds. The service now says what it
//      did (insert / remove / change) and the feed applies that absolutely.
// D2 · a group join or leave whose answer was lost (isNetworkFailure) may
//      have been stored: the groups are read again (LA-1 #6). A refusal the
//      server answered reads nothing.

const _uid = '00000000-0000-4000-8000-0000000033d1';
const _gid = '11111111-1111-4111-8111-1111111133d2';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp = DateTime.now()
          .add(const Duration(days: 3650))
          .millisecondsSinceEpoch ~/
      1000;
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

/// One post by someone else, `post_reactions` as the server keeps it, and
/// `community_group_members` writes that can fail in either way.
class _Server extends http.BaseClient {
  final reactions = <Map<String, Object?>>[];

  /// When set, a reaction write is COMMITTED on arrival and its answer is
  /// held until this completes.
  Completer<void>? holdReactionWrite;

  /// Signals that a held reaction write has arrived (and committed).
  Completer<void>? reactionWriteArrived;

  /// Group membership writes: 'ok', 'lost' (SocketException after the server
  /// recorded it), or 'refused' (an answered 500).
  String groupWrite = 'ok';
  int groupWritesRecorded = 0;

  final requests = <http.BaseRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    final path = request.url.path;
    final q = request.url.queryParameters;
    if (path.endsWith('/community_posts')) {
      return _json([
        {
          'id': 'p1',
          'user_id': 'someone-else',
          'content': 'Hit a new deadlift PR today',
          'post_type': 'general',
          'image_urls': [],
          'created_at': '2026-11-12T09:00:00Z',
          'public_profiles': {
            'first_name': 'Sam',
            'last_name': 'Rae',
            'role': 'client'
          },
        },
      ], 200, request);
    }
    if (path.endsWith('/post_comments')) return _json([], 200, request);
    if (path.endsWith('/post_reactions')) {
      if (request.method == 'GET') {
        final single =
            request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
        final mine = q['user_id'] == 'eq.$_uid';
        final rows = mine
            ? reactions.where((r) => r['user_id'] == _uid).toList()
            : [...reactions];
        if (single) {
          return _json(rows.isEmpty ? null : rows.first, 200, request);
        }
        return _json(rows, 200, request);
      }
      // A write: committed now.
      switch (request.method) {
        case 'DELETE':
          reactions.removeWhere((r) => 'eq.${r['id']}' == q['id']);
        case 'PATCH':
          final body = jsonDecode((request as http.Request).body) as Map;
          for (final r in reactions) {
            if ('eq.${r['id']}' == q['id']) {
              r['reaction_type'] = body['reaction_type'];
            }
          }
        case 'POST':
          final body = jsonDecode((request as http.Request).body) as Map;
          reactions.add({
            ...body.cast<String, Object?>(),
            'id': 'r${reactions.length + 9}'
          });
      }
      final arrived = reactionWriteArrived;
      if (arrived != null && !arrived.isCompleted) arrived.complete();
      final hold = holdReactionWrite;
      if (hold != null) await hold.future;
      return _json(null, request.method == 'POST' ? 201 : 204, request);
    }
    if (path.endsWith('/community_group_members') &&
        (request.method == 'POST' || request.method == 'DELETE')) {
      switch (groupWrite) {
        case 'lost':
          groupWritesRecorded++;
          throw const SocketException('connection reset by peer');
        case 'refused':
          return _json({'code': 'XX000', 'message': 'upstream refused'}, 500,
              request);
        default:
          groupWritesRecorded++;
          return request.method == 'POST'
              ? _json(null, 201, request)
              : _json([
                  {'id': '22222222-2222-4222-8222-222222222222'}
                ], 200, request);
      }
    }
    return _json([], 200, request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

CommunityGroup _group({required bool joined}) => CommunityGroup(
    id: _gid,
    name: 'Alpha Lifters',
    description: '',
    emoji: '💪',
    memberCount: 3,
    isJoined: joined);

void main() {
  late _Server server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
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
      ..reactions.clear()
      ..holdReactionWrite = null
      ..reactionWriteArrived = null
      ..groupWrite = 'ok'
      ..groupWritesRecorded = 0
      ..requests.clear();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  // ── D1 ────────────────────────────────────────────────────────────────────

  Future<ProviderContainer> loadFeed() async {
    final app = ProviderContainer();
    addTearDown(app.dispose);
    app.listen(postNotifierProvider, (_, __) {});
    await pumpEventQueue();
    expect(app.read(postNotifierProvider).valueOrNull, hasLength(1),
        reason: 'guard the premise: the feed loaded');
    return app;
  }

  CommunityPost post(ProviderContainer app) =>
      app.read(postNotifierProvider).value!.single;

  List<ReactionType> mine(CommunityPost p) =>
      [for (final r in p.reactions) if (r.userId == _uid) r.type];

  /// Taps [type] on p1; the write commits, a feed re-read answers (showing
  /// the committed state), then the write's answer arrives.
  Future<void> tapWithReadBetween(ProviderContainer app, ReactionType type) async {
    server
      ..holdReactionWrite = Completer<void>()
      ..reactionWriteArrived = Completer<void>();
    final n = app.read(postNotifierProvider.notifier);
    final tap = n.toggleReaction('p1', type);
    await server.reactionWriteArrived!.future;
    await n.reload(); // lands between the commit and the answer
    server.holdReactionWrite!.complete();
    await tap;
    await pumpEventQueue();
  }

  group('D1 · the reaction shown is what the server did', () {
    test('a Like committed, re-read before its answer, stays liked', () async {
      final app = await loadFeed();
      expect(post(app).isLiked, isFalse);

      await tapWithReadBetween(app, ReactionType.like);

      expect(server.reactions.single['reaction_type'], 'like',
          reason: 'guard: the server holds the Like');
      expect(post(app).isLiked, isTrue,
          reason: 'THE defect: the relative toggle took the Like away on '
              'screen after the re-read had already shown it');
      expect(mine(post(app)), [ReactionType.like]);
    });

    test('a Like taken back, re-read before its answer, stays taken back',
        () async {
      server.reactions.add(
          {'id': 'r1', 'post_id': 'p1', 'user_id': _uid, 'reaction_type': 'like'});
      final app = await loadFeed();
      expect(post(app).isLiked, isTrue);

      await tapWithReadBetween(app, ReactionType.like);

      expect(server.reactions, isEmpty, reason: 'guard: the server removed it');
      expect(post(app).isLiked, isFalse,
          reason: 'THE defect: the relative toggle added the Like back');
      expect(mine(post(app)), isEmpty);
    });

    test('a switch to Fire, re-read before its answer, shows one Fire',
        () async {
      server.reactions.add(
          {'id': 'r1', 'post_id': 'p1', 'user_id': _uid, 'reaction_type': 'like'});
      final app = await loadFeed();

      await tapWithReadBetween(app, ReactionType.fire);

      expect(server.reactions.single['reaction_type'], 'fire');
      expect(mine(post(app)), [ReactionType.fire],
          reason: 'the relative toggle saw Fire already there and removed it');
      expect(post(app).isLiked, isFalse);
    });

    test('control: no read between, a first Like is shown once', () async {
      final app = await loadFeed();
      await app.read(postNotifierProvider.notifier).toggleLike('p1');
      expect(server.reactions, hasLength(1));
      expect(post(app).isLiked, isTrue);
      expect(mine(post(app)), [ReactionType.like]);
    });

    test('control: no read between, Like then Like again takes it back',
        () async {
      final app = await loadFeed();
      final n = app.read(postNotifierProvider.notifier);
      await n.toggleLike('p1');
      await n.toggleLike('p1');
      expect(server.reactions, isEmpty);
      expect(post(app).isLiked, isFalse);
      expect(mine(post(app)), isEmpty);
    });

    test('control: no read between, Like then Fire switches', () async {
      final app = await loadFeed();
      final n = app.read(postNotifierProvider.notifier);
      await n.toggleLike('p1');
      await n.toggleReaction('p1', ReactionType.fire);
      expect(server.reactions.single['reaction_type'], 'fire');
      expect(mine(post(app)), [ReactionType.fire]);
      expect(post(app).isLiked, isFalse);
    });
  });

  // ── D2 ────────────────────────────────────────────────────────────────────

  group('D2 · a join or leave whose answer was lost re-reads the groups', () {
    test('join, answer lost: false, recorded, and the groups are re-read',
        () async {
      server.groupWrite = 'lost';
      var rereads = 0;
      final n = GroupNotifier(LiveCommunityService(),
          reread: () => rereads++, owner: (uid: _uid));
      addTearDown(n.dispose);

      expect(await n.toggleJoin(_group(joined: false)), isFalse,
          reason: 'still told it failed');
      expect(server.groupWritesRecorded, 1, reason: 'guard: it was stored');
      expect(reported.map((f) => f.origin), contains('community.joinGroup'),
          reason: 'the error is still recorded');
      expect(rereads, 1,
          reason: 'THE defect: the join may be stored, and "Join" stayed '
              'until a Retry or a reload');
    });

    test('join refused by the server: false, and nothing is re-read',
        () async {
      server.groupWrite = 'refused';
      var rereads = 0;
      final n = GroupNotifier(LiveCommunityService(),
          reread: () => rereads++, owner: (uid: _uid));
      addTearDown(n.dispose);

      expect(await n.toggleJoin(_group(joined: false)), isFalse);
      expect(rereads, 0, reason: 'an answered refusal stored nothing');
    });

    test('leave, answer lost: false, recorded, and the groups are re-read',
        () async {
      server.groupWrite = 'lost';
      var rereads = 0;
      final n = GroupNotifier(LiveCommunityService(),
          reread: () => rereads++, owner: (uid: _uid));
      addTearDown(n.dispose);

      expect(await n.toggleJoin(_group(joined: true)), isFalse);
      expect(server.groupWritesRecorded, 1);
      expect(reported.map((f) => f.origin), contains('community.leaveGroup'));
      expect(rereads, 1,
          reason: 'THE defect: the leave may be stored, and the member was '
              'still shown in the group');
    });

    test('leave refused by the server: false, and nothing is re-read',
        () async {
      server.groupWrite = 'refused';
      var rereads = 0;
      final n = GroupNotifier(LiveCommunityService(),
          reread: () => rereads++, owner: (uid: _uid));
      addTearDown(n.dispose);

      expect(await n.toggleJoin(_group(joined: true)), isFalse);
      expect(rereads, 0);
    });

    test('a later successful join clears the kept error (no stale re-read)',
        () async {
      final svc = LiveCommunityService();
      server.groupWrite = 'lost';
      var rereads = 0;
      final n = GroupNotifier(svc, reread: () => rereads++, owner: (uid: _uid));
      addTearDown(n.dispose);
      await n.toggleJoin(_group(joined: false));
      expect(rereads, 1);

      server.groupWrite = 'refused';
      expect(await n.toggleJoin(_group(joined: false)), isFalse);
      expect(rereads, 1,
          reason: 'the refusal is judged by its own error, not the earlier '
              'lost one');

      server.groupWrite = 'ok';
      expect(await n.toggleJoin(_group(joined: false)), isTrue);
      expect(rereads, 1);
    });

    test('control: a join and a leave that worked re-read nothing', () async {
      var rereads = 0;
      final n = GroupNotifier(LiveCommunityService(),
          reread: () => rereads++, owner: (uid: _uid));
      addTearDown(n.dispose);
      expect(await n.toggleJoin(_group(joined: false)), isTrue);
      expect(await n.toggleJoin(_group(joined: true)), isTrue);
      expect(rereads, 0);
      expect(reported, isEmpty);
    });
  });
}
