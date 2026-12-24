import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/community/data/community_service.dart';
import 'package:circle_fitness/features/community/data/live_community_service.dart';
import 'package:circle_fitness/features/community/data/models/post_model.dart'
    show ReactionType;
import 'package:circle_fitness/features/community/domain/community_provider.dart';
import 'package:circle_fitness/features/community/presentation/community_screen.dart';
import 'package:circle_fitness/features/community/presentation/pods/pods_screen.dart';
import 'package:circle_fitness/features/community/presentation/widgets/community_safety_sheets.dart';
import 'package:circle_fitness/features/community/presentation/widgets/post_card.dart';
import 'package:circle_fitness/features/coach/data/score_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 16 · Community audit (cplus-run/mission16/community/COMMUNITY_AUDIT.md).
// Each group pins one confirmed defect, against the real screens and notifier
// over a fake PostgREST that answers as the server does for these reads:
// eq./in. filters, the feed cursor, multi-column order, offset/limit, the
// hosted 1000-row cap per read (cut short without an error), a
// UNIQUE(post_id, user_id) on reactions, and maybeSingle's object reads.
//
// COM-1  a comment being written moved to another post when the feed shifted
// COM-2  sending a comment blanked the feed (full-screen spinner; a failed
//        re-read replaced it with "Couldn't load posts")
// COM-3  group memberships past the 1000-row cap were lost (Joined / counts)
// COM-5  the "Coach" badge never showed (roles are stored lowercase)
// COM-6  a double-tap on Like sent two inserts: a false "Couldn't save"
// COM-7  "Load more" and a re-read of the feed overwrote each other
// COM-8  an open pod's bottom row overflowed on a narrow phone
// COM-9  a long author name overflowed the post header
// COM-10 the Blocked members sheet overflowed past a handful of members
//
// HOW TO SEE IT FAIL: put back the files in
// cplus-run/mission16/before_copies/community.

const _me = '00000000-0000-4000-8000-00000000a16c';
const _sam = '00000000-0000-4000-8000-000000005a16';
const _cora = '00000000-0000-4000-8000-00000000c016';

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

typedef _Call = ({
  String method,
  String table,
  Map<String, String> query,
  Object? body
});

class _Server extends http.BaseClient {
  static const maxRows = 1000;
  final tables = <String, List<Map<String, Object?>>>{};
  final calls = <_Call>[];

  /// While true, each read of the feed (not of one post) waits for the test to release it, in
  /// whatever order the test chooses.
  bool holdFeed = false;
  final held = <Completer<void>>[];

  /// While true, each page of a feed read's reactions (not the one-row read
  /// a reaction makes first) is answered when it arrives and delivered when
  /// the test releases it.
  bool holdReactionPages = false;

  /// While true, a read of the feed fails (a server error).
  bool feedDown = false;

  var _ids = 0;

  void reset() {
    tables
      ..clear()
      ..['community_posts'] = []
      ..['post_comments'] = []
      ..['post_reactions'] = []
      ..['community_groups'] = []
      ..['community_group_members'] = []
      ..['community_blocks'] = []
      ..['public_profiles'] = []
      ..['accountability_pods'] = [];
    calls.clear();
    holdFeed = false;
    holdReactionPages = false;
    held.clear();
    feedDown = false;
  }

  Iterable<_Call> writes(String table) =>
      calls.where((c) => c.table == table && c.method != 'GET');

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final segs = request.url.pathSegments;
    final table = segs.isEmpty ? '' : segs.last;
    final q = request.url.queryParameters;
    Object? body;
    if (request is http.Request && request.body.isNotEmpty) {
      body = jsonDecode(request.body);
    }
    calls.add((method: request.method, table: table, query: q, body: body));

    if (table == 'delete_own_community_content') {
      return _json('deleted', request);
    }
    final rows = tables.putIfAbsent(table, () => []);

    // The feed's reads (ordered), not the one-post read a new comment makes
    // to notify the post's author.
    if (table == 'community_posts' &&
        request.method == 'GET' &&
        q['order'] != null) {
      // Answered as the table is when the request arrives; held, it is only
      // DELIVERED later.
      final answer = feedDown
          // 500, not 503: postgrest retries a GET answered 503 on its own.
          ? _json({
              'code': 'XX000',
              'message': 'internal error',
              'details': null,
              'hint': null
            }, request, status: 500)
          : _read(rows, q, request);
      if (holdFeed) {
        final gate = Completer<void>();
        held.add(gate);
        await gate.future;
      }
      return answer;
    }
    if (table == 'post_reactions' &&
        request.method == 'GET' &&
        holdReactionPages &&
        q['offset'] != null) {
      final answer = _read(rows, q, request);
      final gate = Completer<void>();
      held.add(gate);
      await gate.future;
      return answer;
    }
    switch (request.method) {
      case 'GET':
        return _read(rows, q, request);
      case 'POST':
        final row = {...(body as Map).cast<String, Object?>()};
        if (table == 'post_reactions' &&
            rows.any((r) =>
                r['post_id'] == row['post_id'] &&
                r['user_id'] == row['user_id'])) {
          return _json({
            'code': '23505',
            'message': 'duplicate key value violates unique constraint '
                '"post_reactions_post_id_user_id_key"',
            'details': null,
            'hint': null
          }, request, status: 409);
        }
        row['id'] ??= 'r${_ids++}';
        row['created_at'] ??= DateTime.now().toUtc().toIso8601String();
        rows.add(row);
        final one =
            request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
        return _json(one ? row : [row], request, status: 201);
      case 'PATCH':
        for (final r in _filter(rows, q)) {
          r.addAll((body as Map).cast<String, Object?>());
        }
        return _json([], request);
      case 'DELETE':
        final gone = _filter(rows, q).toList();
        rows.removeWhere(gone.contains);
        return _json(gone, request);
    }
    return _json([], request);
  }

  Iterable<Map<String, Object?>> _filter(
      List<Map<String, Object?>> rows, Map<String, String> q) {
    Iterable<Map<String, Object?>> out = rows;
    for (final e in q.entries) {
      final v = e.value;
      if (e.key.contains('.')) {
        // A filter on an embedded resource (`!inner`): rows without a match go.
        final [embed, col] = e.key.split('.');
        out = out.where((r) => (r[embed] as List? ?? const []).any((m) =>
            v.startsWith('eq.') && '${(m as Map)[col]}' == v.substring(3)));
        continue;
      }
      if (v.startsWith('eq.')) {
        out = out.where((r) => '${r[e.key]}' == v.substring(3));
      } else if (v.startsWith('in.(')) {
        final set = v
            .substring(4, v.length - 1)
            .split(',')
            .map((s) => s.replaceAll('"', ''))
            .toSet();
        out = out.where((r) => set.contains('${r[e.key]}'));
      }
    }
    return out;
  }

  http.StreamedResponse _read(List<Map<String, Object?>> all,
      Map<String, String> q, http.BaseRequest r) {
    var rows = _filter(all, q).toList();
    if (identical(all, tables['community_posts'])) {
      // As the RESTRICTIVE policy does: a blocked author's posts are not read.
      final blocked = {
        for (final b in tables['community_blocks']!)
          if (b['blocker_id'] == _me) b['blocked_id']
      };
      rows = rows.where((p) => !blocked.contains(p['user_id'])).toList();
    }
    final or = q['or'];
    if (or != null) {
      final m = RegExp(
              r'^\(created_at\.lt\.(.+?),and\(created_at\.eq\.(.+?),id\.lt\.(.+?)\)\)$')
          .firstMatch(or);
      if (m == null) throw StateError('unexpected or=$or');
      final at = DateTime.parse(m.group(1)!);
      final id = m.group(3)!;
      rows = rows.where((row) {
        final c = DateTime.parse('${row['created_at']}');
        return c.isBefore(at) ||
            (c.isAtSameMomentAs(at) && '${row['id']}'.compareTo(id) < 0);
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
    if (r.headers['Accept']?.contains('vnd.pgrst.object') ?? false) {
      return _json(rows.isEmpty ? null : rows.first, r);
    }
    return _json(rows, r);
  }

  http.StreamedResponse _json(Object? body, http.BaseRequest r,
          {int status = 200}) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

final _server = _Server();

Map<String, Object?> _post(String id, String author, String content, int minute,
        {String first = 'Sam', String last = 'Rae', String role = 'client'}) =>
    {
      'id': id,
      'user_id': author,
      'content': content,
      'post_type': 'general',
      'image_urls': [],
      'moderation_state': 'visible',
      'created_at': DateTime.utc(2026, 12, 1)
          .add(Duration(minutes: minute))
          .toIso8601String(),
      'public_profiles': {
        'id': author,
        'first_name': first,
        'last_name': last,
        'role': role
      },
    };

void main() {
  final reported = <AppFailure>[];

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

  setUp(() {
    _server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });

  tearDown(resetFailureSink);

  Future<ProviderContainer> showFeed(WidgetTester t,
      {Size size = const Size(500, 2400)}) async {
    await t.binding.setSurfaceSize(size);
    addTearDown(() => t.binding.setSurfaceSize(null));
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: CommunityScreen())));
    await t.pumpAndSettle();
    return c;
  }

  Finder commentField() => find.widgetWithText(TextField, 'Write a comment...');

  // ── COM-1 ──────────────────────────────────────────────────────────────────
  group('COM-1 · a comment being written stays with its post', () {
    testWidgets(
        'a post above it leaving the feed does not move the draft to another post',
        (t) async {
      _server.tables['community_posts']!.addAll([
        _post('p-x', _me, 'My own newest post', 30,
            first: 'Me', last: 'Myself'),
        _post('p-a', _sam, 'Post A by Sam', 20),
        _post('p-b', _sam, 'Post B by Sam', 10),
      ]);
      final c = await showFeed(t);
      // Open A's comments (the second card) and start writing.
      await t.tap(find.byIcon(Icons.chat_bubble_outline).at(1));
      await t.pumpAndSettle();
      await t.enterText(commentField(), 'Well done on A');
      // The post above A leaves the feed (deleted, hidden, its author blocked).
      c.read(postNotifierProvider.notifier).dropPost('p-x');
      await t.pumpAndSettle();
      expect(find.text('My own newest post'), findsNothing,
          reason: 'premise: the feed shifted');
      expect(find.text('Well done on A'), findsOneWidget,
          reason: 'the draft is still on screen');
      final card = find.ancestor(
          of: find.text('Well done on A'), matching: find.byType(PostCard));
      expect(find.descendant(of: card, matching: find.text('Post A by Sam')),
          findsOneWidget,
          reason:
              'THE defect: the open box and its text were now under Post B');
      await t.tap(find.byIcon(Icons.send));
      await t.pumpAndSettle();
      final sent = _server.writes('post_comments').toList();
      expect(sent, hasLength(1));
      expect((sent.single.body as Map)['post_id'], 'p-a',
          reason: 'THE defect: Send posted the comment on Post B');
    });
  });

  // ── COM-2 ──────────────────────────────────────────────────────────────────
  group('COM-2 · sending a comment keeps the feed on screen', () {
    setUp(() {
      _server.tables['community_posts']!.addAll([
        _post('p-a', _sam, 'Post A by Sam', 20),
        _post('p-b', _sam, 'Post B by Sam', 10),
      ]);
    });

    testWidgets(
        'while the feed is read again, it stays (no full-screen spinner)',
        (t) async {
      await showFeed(t);
      await t.tap(find.byIcon(Icons.chat_bubble_outline).at(1));
      await t.pumpAndSettle();
      await t.enterText(commentField(), 'Nice one');
      _server.holdFeed = true;
      await t.tap(find.byIcon(Icons.send));
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 20));
      }
      expect(_server.held, hasLength(1),
          reason: 'premise: the re-read is on its way');
      expect(find.text('Post A by Sam'), findsOneWidget,
          reason: 'THE defect: the feed was replaced by a spinner');
      expect(find.text('Post B by Sam'), findsOneWidget);
      expect(commentField(), findsOneWidget,
          reason: 'the open thread is still open');
      _server.holdFeed = false;
      for (final g in _server.held) {
        g.complete();
      }
      await t.pumpAndSettle();
      expect(find.text('Nice one'), findsOneWidget,
          reason: 'the saved comment is shown');
    });

    testWidgets(
        'a failed re-read after a saved comment keeps the feed, and is recorded',
        (t) async {
      await showFeed(t);
      await t.tap(find.byIcon(Icons.chat_bubble_outline).first);
      await t.pumpAndSettle();
      await t.enterText(commentField(), 'Saved, then the read fails');
      _server.feedDown = true;
      await t.tap(find.byIcon(Icons.send));
      await t.pumpAndSettle();
      expect(_server.writes('post_comments'), hasLength(1),
          reason: 'premise: the comment was saved');
      expect(find.text("Couldn't load posts"), findsNothing,
          reason:
              'THE defect: a saved comment ended in "Couldn\'t load posts"');
      expect(find.text('Post A by Sam'), findsOneWidget);
      expect(find.text('Post B by Sam'), findsOneWidget);
      expect(reported.map((f) => f.origin), contains('PostNotifier.reload'),
          reason: 'the failed read is not dropped');
    });

    testWidgets(
        'control: a feed that never loaded still says so, with Try again',
        (t) async {
      _server.feedDown = true;
      await showFeed(t);
      expect(find.text("Couldn't load posts"), findsOneWidget);
      _server.feedDown = false;
      await t.tap(find.text('Try again'));
      await t.pumpAndSettle();
      expect(find.text('Post A by Sam'), findsOneWidget);
    });
  });

  // ── COM-5 / COM-9 ──────────────────────────────────────────────────────────
  group('the post header', () {
    testWidgets(
        "COM-5 · a coach's post carries the Coach badge; a client's does not",
        (t) async {
      _server.tables['community_posts']!.addAll([
        _post('p-coach', _cora, 'Form tip from your coach', 20,
            first: 'Cora', last: 'Lane', role: 'coach'),
        _post('p-client', _sam, 'Client post', 10),
      ]);
      await showFeed(t);
      Finder badgeIn(String content) => find.descendant(
          of: find.ancestor(
              of: find.text(content), matching: find.byType(PostCard)),
          matching: find.text('Coach'));
      expect(badgeIn('Form tip from your coach'), findsOneWidget,
          reason: "THE defect: 'coach' (as stored) never equalled 'Coach'");
      expect(find.text('Coach'), findsOneWidget,
          reason: 'one badge: the client has none');
    });

    testWidgets('COM-9 · a long author name fits the header on a narrow phone',
        (t) async {
      _server.tables['community_posts']!.add(_post('p-long', _cora, 'Hello', 20,
          first: 'Maximiliana-Alexandrina',
          last: 'Featherstonehaugh-Montgomery',
          role: 'coach'));
      await showFeed(t, size: const Size(320, 1400));
      expect(t.takeException(), isNull,
          reason: 'THE defect: a RenderFlex overflow');
      expect(find.textContaining('Maximiliana'), findsOneWidget);
      expect(find.text('Coach'), findsOneWidget,
          reason: 'the badge is still shown beside it');
    });
  });

  // ── COM-6 ──────────────────────────────────────────────────────────────────
  group('COM-6 · a double-tap on Like', () {
    testWidgets('sends one reaction and says nothing failed', (t) async {
      _server.tables['community_posts']!
          .add(_post('p-a', _sam, 'Post A by Sam', 20));
      await showFeed(t);
      final like = find.text('Like');
      await t.tap(like);
      await t.tap(like); // before the first one has answered
      await t.pumpAndSettle();
      expect(_server.writes('post_reactions'), hasLength(1),
          reason:
              'THE defect: two inserts, the second refused by UNIQUE(post_id, user_id)');
      expect(find.textContaining("Couldn't"), findsNothing,
          reason: 'THE defect: a false "Couldn\'t save your reaction"');
      expect(find.text('Liked'), findsOneWidget);
      expect(_server.tables['post_reactions'], hasLength(1));
    });

    testWidgets(
        'control: a second tap after the first is saved takes the like back',
        (t) async {
      _server.tables['community_posts']!
          .add(_post('p-a', _sam, 'Post A by Sam', 20));
      await showFeed(t);
      await t.tap(find.text('Like'));
      await t.pumpAndSettle();
      expect(find.text('Liked'), findsOneWidget);
      await t.tap(find.text('Liked'));
      await t.pumpAndSettle();
      expect(find.text('Like'), findsOneWidget);
      expect(_server.tables['post_reactions'], isEmpty);
    });
  });

  // ── COM-7 ──────────────────────────────────────────────────────────────────
  group('COM-7 · reads of the feed that overlap', () {
    void seed(int n) => _server.tables['community_posts']!.addAll([
          for (var i = 0; i < n; i++)
            _post('p${i.toString().padLeft(3, '0')}', _sam, 'post $i', i),
        ]);

    Future<PostNotifier> loaded([int shown = communityFeedPageSize]) async {
      final n = PostNotifier(
          LiveCommunityService(), CommunityService(), ScoreService());
      addTearDown(n.dispose);
      for (var i = 0; i < 100 && !n.state.hasValue; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(n.state.valueOrNull, hasLength(shown), reason: 'premise: loaded');
      return n;
    }

    Future<void> settle() async {
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    test(
        'a page that arrives after a fresher read does not put back the older feed',
        () async {
      seed(70);
      final n = await loaded();
      _server.holdFeed = true;
      final more = n.loadMore();
      await settle();
      // A post is made; then the feed is read from the top (a comment sent).
      _server.tables['community_posts']!
          .add(_post('p-new', _sam, 'brand new', 999));
      final again = n.reload();
      await settle();
      expect(_server.held, hasLength(2),
          reason: 'premise: both reads are on their way');
      _server.holdFeed = false;
      _server.held[1].complete(); // the re-read answers first…
      await again;
      _server.held[0].complete(); // …then the older page
      await more;
      final ids = n.state.requireValue.map((p) => p.id).toList();
      expect(ids.first, 'p-new',
          reason:
              'THE defect: the page was added to the feed as it was BEFORE the re-read');
      expect(ids.toSet().length, ids.length, reason: 'no post twice');
      expect(n.loadingMore, isFalse);
    });

    test('an older re-read that answers last does not replace a newer one',
        () async {
      seed(10);
      final n = await loaded(10);
      _server.holdFeed = true;
      final first = n.reload();
      await settle();
      _server.tables['community_posts']!
          .add(_post('p-new', _sam, 'brand new', 999));
      final second = n.reload();
      await settle();
      expect(_server.held, hasLength(2),
          reason: 'premise: both reads are on their way');
      _server.holdFeed = false;
      _server.held[1].complete();
      await second;
      _server.held[0].complete();
      await first;
      expect(n.state.requireValue.first.id, 'p-new',
          reason: 'THE defect: the older answer replaced the newer one');
    });
  });

  // ── Review of COM-2 / COM-6 / COM-7 ───────────────────────────────────────
  // COM-2 keeps the feed on screen, and usable, while it is read again (after
  // every comment and unblock). What the member does in that window must not
  // be undone by the re-read's older answer, and "Load more" must not add a
  // page past a feed that is about to change under it.
  group('while the feed is being read again', () {
    void seed(int n) => _server.tables['community_posts']!.addAll([
          for (var i = 0; i < n; i++)
            _post('p${i.toString().padLeft(3, '0')}', i.isEven ? _sam : _cora,
                'post $i', i),
        ]);

    Future<PostNotifier> loaded(int shown) async {
      final n = PostNotifier(
          LiveCommunityService(), CommunityService(), ScoreService());
      addTearDown(n.dispose);
      for (var i = 0; i < 100 && !n.state.hasValue; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(n.state.valueOrNull, hasLength(shown), reason: 'premise: loaded');
      return n;
    }

    Future<void> settle() async {
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    /// Starts a re-read of the feed that is held until [release].
    Future<({Future<void> done, void Function() release})> heldReload(
        PostNotifier n) async {
      _server.holdFeed = true;
      final done = n.reload();
      await settle();
      expect(_server.held, hasLength(1),
          reason: 'premise: the re-read is on its way');
      _server.holdFeed = false;
      return (
        done: done,
        release: () {
          for (final g in _server.held) {
            if (!g.isCompleted) g.complete();
          }
        }
      );
    }

    test('"Load more" pressed meanwhile skips no post', () async {
      seed(70);
      final n = await loaded(communityFeedPageSize);
      // Two posts are made; then the feed is read again (a comment sent).
      _server.tables['community_posts']!
        ..add(_post('n1', _sam, 'new 1', 900))
        ..add(_post('n2', _sam, 'new 2', 901));
      final r = await heldReload(n);
      _server.holdFeed = true;
      final more = n.loadMore();
      await settle();
      _server.holdFeed = false;
      _server.held.first.complete(); // the re-read answers first…
      await r.done;
      r.release(); // …then the page, if one was asked for
      await more;
      await settle();
      final ids = n.state.requireValue.map((p) => p.id).toList();
      final all = [..._server.tables['community_posts']!]
        ..sort((a, b) => '${b['created_at']}'.compareTo('${a['created_at']}'));
      expect(ids, [for (final p in all.take(ids.length)) p['id']],
          reason:
              'THE defect: a page read past the old feed was added under the new one, '
              'and the posts between them were never shown');
      expect(n.loadingMore, isFalse);
    });

    test('a like given meanwhile stays liked', () async {
      seed(3);
      final n = await loaded(3);
      // The re-read has read the posts and is reading their reactions when
      // the like is saved.
      _server.holdReactionPages = true;
      final done = n.reload();
      await settle();
      expect(_server.held, hasLength(1),
          reason: "premise: the reactions read is on its way");
      _server.holdReactionPages = false;
      final r = (done: done, release: () => _server.held.single.complete());
      await n.toggleLike('p001');
      expect(n.state.requireValue.firstWhere((p) => p.id == 'p001').isLiked,
          isTrue,
          reason: 'premise: drawn liked');
      r.release();
      await r.done;
      await settle();
      expect(_server.tables['post_reactions'], hasLength(1),
          reason: 'premise: saved');
      expect(n.state.requireValue.firstWhere((p) => p.id == 'p001').isLiked,
          isTrue,
          reason:
              'THE defect: the older answer drew it un-liked; the next tap took the saved like away');
    });

    test('an author blocked meanwhile stays hidden', () async {
      seed(4);
      final n = await loaded(4);
      final r = await heldReload(n);
      await n.blockAuthor(_cora);
      expect(n.state.requireValue.where((p) => p.userId == _cora), isEmpty,
          reason: 'premise: hidden at once');
      r.release();
      await r.done;
      await settle();
      expect(n.state.requireValue.where((p) => p.userId == _cora), isEmpty,
          reason:
              "THE defect: the older answer put the blocked member's posts back");
      expect(n.state.requireValue, isNotEmpty);
    });

    test('a post made meanwhile stays, once', () async {
      seed(3);
      final n = await loaded(3);
      final r = await heldReload(n);
      await n.addPost('fresh post');
      r.release();
      await r.done;
      await settle();
      final mine = n.state.requireValue.where((p) => p.content == 'fresh post');
      expect(mine, hasLength(1),
          reason: 'THE defect: the older answer dropped the new post');
    });

    test(
        'control: with nothing done meanwhile, the answer is shown as read, once',
        () async {
      seed(3);
      final n = await loaded(3);
      final before =
          _server.calls.where((c) => c.table == 'community_posts').length;
      final r = await heldReload(n);
      r.release();
      await r.done;
      await settle();
      expect(_server.calls.where((c) => c.table == 'community_posts').length,
          before + 1,
          reason: 'one read, not read again');
      expect(n.state.requireValue, hasLength(3));
    });
  });

  group('COM-6 · a different reaction chosen while the first is on its way',
      () {
    test(
        'is not dropped: the post ends with the second, in one row, and nothing failed',
        () async {
      _server.tables['community_posts']!
          .add(_post('p-a', _sam, 'Post A by Sam', 20));
      final n = PostNotifier(
          LiveCommunityService(), CommunityService(), ScoreService());
      addTearDown(n.dispose);
      for (var i = 0; i < 100 && !n.state.hasValue; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final like = n.toggleLike('p-a');
      final fire = n.toggleReaction('p-a', ReactionType.fire);
      await Future.wait([like, fire]);
      expect(_server.tables['post_reactions'], hasLength(1));
      expect(_server.tables['post_reactions']!.single['reaction_type'], 'fire',
          reason: 'THE defect: the second choice was ignored without a word');
      final mine =
          n.state.requireValue.single.reactions.where((r) => r.userId == _me);
      expect(mine.map((r) => r.type), [ReactionType.fire]);
    });
  });

  // ── COM-3 ──────────────────────────────────────────────────────────────────
  group('COM-3 · group memberships past the 1000-row cap', () {
    test("are all counted, and mine is found wherever it falls", () async {
      _server.tables['community_groups']!.addAll([
        {'id': 'g-big', 'name': 'Big group', 'description': '', 'emoji': '💪'},
        {'id': 'g-mine', 'name': 'My group', 'description': '', 'emoji': '🏃'},
      ]);
      _server.tables['community_group_members']!.addAll([
        for (var i = 0; i < 1200; i++)
          {
            'id': 'm${i.toString().padLeft(5, '0')}',
            'group_id': 'g-big',
            'user_id': 'u-$i'
          },
        {'id': 'm99999', 'group_id': 'g-mine', 'user_id': _me},
      ]);
      final groups = await LiveCommunityService().getGroups();
      final big = groups.singleWhere((g) => g.id == 'g-big');
      final mine = groups.singleWhere((g) => g.id == 'g-mine');
      expect(mine.isJoined, isTrue,
          reason:
              'THE defect: my membership was row 1201 of one read cut at 1000');
      expect(mine.memberCount, 1);
      expect(big.memberCount, 1200, reason: 'THE defect: counted as 1000');
    });
  });

  // ── COM-10 ─────────────────────────────────────────────────────────────────
  group('COM-10 · the Blocked members sheet', () {
    testWidgets(
        'lists many members on a phone without overflowing; each is reachable',
        (t) async {
      _server.tables['community_blocks']!.addAll([
        for (var i = 1; i <= 14; i++)
          {
            'blocker_id': _me,
            'blocked_id': 'u-$i',
            'created_at': '2026-12-01T00:00:${10 + i}Z'
          },
      ]);
      _server.tables['public_profiles']!.addAll([
        for (var i = 1; i <= 14; i++)
          {'id': 'u-$i', 'first_name': 'Blocked', 'last_name': '$i'},
      ]);
      await t.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(ProviderScope(
          child: MaterialApp(
              home: Builder(
                  builder: (context) => Scaffold(
                      body: Center(
                          child: TextButton(
                              onPressed: () => openBlockedMembers(context),
                              child: const Text('open'))))))));
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull,
          reason: 'THE defect: a RenderFlex overflow');
      expect(find.text('Blocked 1'), findsOneWidget);
      await t.scrollUntilVisible(find.text('Blocked 14'), 120,
          scrollable: find
              .descendant(
                  of: find.byType(BlockedMembersSheet),
                  matching: find.byType(Scrollable))
              .first);
      expect(find.text('Blocked 14'), findsOneWidget);
    });
  });

  // ── COM-8 ──────────────────────────────────────────────────────────────────
  group('COM-8 · an open pod on a narrow phone', () {
    testWidgets("its bottom row fits: members, schedule and Join", (t) async {
      _server.tables['accountability_pods']!.add({
        'id': 'pod-1',
        'name': 'Morning crew',
        'description': 'Early risers',
        'status': 'open',
        'member_count': 3,
        'max_members': 8,
        'meeting_frequency': 'Weekly video check-ins',
        'coach_id': _cora,
        'public_profiles': {'first_name': 'Cora', 'last_name': 'Lane'},
      });
      await t.binding.setSurfaceSize(const Size(320, 1200));
      addTearDown(() => t.binding.setSurfaceSize(null));
      t.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      await t.pumpWidget(const MaterialApp(home: PodsScreen()));
      await t.pumpAndSettle();
      expect(find.text('Morning crew'), findsOneWidget,
          reason: 'premise: the pod is shown');
      expect(t.takeException(), isNull,
          reason: 'THE defect: a RenderFlex overflow');
      expect(find.text('Join'), findsOneWidget);
      expect(find.textContaining('Weekly video check-ins'), findsOneWidget);
    });
  });
}
