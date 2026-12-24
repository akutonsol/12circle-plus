import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/features/community/presentation/community_screen.dart';
import 'package:circle_fitness/features/community/presentation/widgets/reaction_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';

// Mission 17 · UX-15 · Community at large text.
//
// Found by a fit-matrix sweep of Community (Feed, comments, Groups, Members,
// Pods, the new-post sheet, the post menu and the report sheet; the probe and
// its log are in cplus-run/mission17/com/). Groups, Members, Pods and both
// sheets fit all 16 cases. A post card did not, from 2× text:
//  * the author's name and the "Coach" badge were one unbounded Row;
//  * the time ("5d ago") was a Row of unbounded texts;
//  * "N comments" sat unbounded beside the reactions, squeezing their chips
//    until those overflowed too;
// and the post menu (Report post / Report <name> / Block <name> / Cancel) did
// not scroll: at 3× on a small phone its last choices were off the sheet and
// could not be reached. Now the badge goes under the name when it must, the
// time wraps, the count goes under the reactions when it must, and the menu
// scrolls. Nothing is shrunk. Also: one comment said "1 comments".
//
// Harness: the fake PostgREST of m16_community_test.dart (copied: reads only).
// MOCKED. HOW TO SEE IT FAIL: the four files in
// cplus-run/mission17/before_copies/ux15/ (failfirst/m17_ux15_prefix.log).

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

  /// A coach's post with one comment and reactions; a client's with two.
  void seed() {
    _server.reset();
    _server.tables['community_posts']!.addAll([
      _post('p1', _cora,
          'Week 6 done. Deadlifts up 10 kg and sleep is finally on track.', 2,
          first: 'Cora', last: 'Lane-Whitfield', role: 'coach'),
      _post('p2', _sam, 'First 5k without stopping', 1,
          first: 'Samantha', last: 'Rae'),
    ]);
    Map<String, Object?> comment(String id, String post, int minute) => {
          'id': id,
          'post_id': post,
          'user_id': _sam,
          'content': 'Amazing work, well done!',
          'created_at':
              '2026-12-01T00:${minute.toString().padLeft(2, '0')}:00Z',
          'public_profiles': {
            'id': _sam,
            'first_name': 'Samantha',
            'last_name': 'Rae'
          },
        };
    _server.tables['post_comments']!.addAll([
      comment('c1', 'p1', 5),
      comment('c2', 'p2', 6),
      comment('c3', 'p2', 7),
    ]);
    _server.tables['post_reactions']!.addAll([
      for (final (i, type) in ['fire', 'fire', 'muscle', 'clap'].indexed)
        {
          'id': 'x$i',
          'post_id': 'p1',
          'user_id': 'u-$i',
          'reaction_type': type
        },
    ]);
  }

  Finder screen() => find.byType(CommunityScreen);

  Future<void> showFeed(WidgetTester t) async {
    seed();
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: CommunityScreen())));
    await t.pumpAndSettle();
  }

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets('$w dp at ${s}x: a post card fits, nothing shrunk',
          (t) async {
        final seen = recordOverflows();
        // Tall: the whole first card, comments open, is laid out and painted.
        fitWindow(t, w, h * 3, s);
        await showFeed(t);
        expect(find.text('Cora Lane-Whitfield'), findsOneWidget,
            reason: 'premise: the feed is shown');
        // At 3× the card is taller than the window: scroll to the button.
        await t.ensureVisible(find.text('Comment').first);
        await t.pumpAndSettle();
        await t.tap(find.text('Comment').first);
        await t.pumpAndSettle();
        expect(find.text('Amazing work, well done!'), findsWidgets,
            reason: 'premise: the comments are open');
        expect(overflowsIn(t, seen, screen()), isEmpty,
            reason: 'THE defect: the name/badge row, the time row or the '
                'reactions row overflowed');
        expectTextNotShrunk(t, screen(), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, screen());
      });

      testWidgets('$w dp at ${s}x: every choice of the post menu is reachable',
          (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h, s);
        await showFeed(t);
        // At large text the header fills a small phone: scroll to the post.
        final actions = find.byKey(const Key('post-actions-p1'));
        await t.dragUntilVisible(actions, screen(), const Offset(0, -80));
        await t.pumpAndSettle();
        await t.tap(actions);
        await t.pumpAndSettle();
        final sheet = find.byType(BottomSheet);
        expect(find.text('Report post'), findsOneWidget, reason: 'premise');
        expect(overflowsIn(t, seen, sheet), isEmpty,
            reason: 'THE defect: the menu ran off the sheet');
        for (final choice in [
          'Report post',
          'Report Cora Lane-Whitfield',
          'Block Cora Lane-Whitfield',
          'Cancel'
        ]) {
          final f = find.descendant(of: sheet, matching: find.text(choice));
          await t.ensureVisible(f);
          await t.pumpAndSettle();
          // Reachable: brought on screen (at 3× a long choice can be taller
          // than the sheet; its tile is tappable wherever it shows).
          expect(t.getRect(f).top, lessThan(h - 20.0),
              reason: 'THE defect: "$choice" was below the screen, out of '
                  'reach');
        }
        await t.tap(find.descendant(of: sheet, matching: find.text('Cancel')));
        await t.pumpAndSettle();
        expect(find.byType(BottomSheet), findsNothing,
            reason: 'Cancel closes the menu');
        expectTextNotShrunk(t, find.byType(MaterialApp), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, find.byType(MaterialApp));
      });
    }
  }

  testWidgets('at 1x on 390 dp the five reactions are pills, not one a row',
      (t) async {
    fitWindow(t, 390, 844 * 3, 1.0);
    await showFeed(t);
    final chips = [
      for (final type in ['like', 'love', 'fire', 'clap', 'strong'])
        t.getRect(find.byKey(ValueKey('reaction-$type')).first),
    ];
    for (final c in chips) {
      expect(c.width, lessThan(100),
          reason: 'THE defect: each chip was as wide as the reactions area');
    }
    final rows = chips.map((c) => c.center.dy.round()).toSet();
    expect(rows.length, lessThanOrEqualTo(2),
        reason: 'THE defect: one chip per row (5 rows)');
  });

  testWidgets('one comment is "1 comment"; two are "2 comments"', (t) async {
    fitWindow(t, 390, 844 * 3, 1.0);
    await showFeed(t);
    expect(find.text('1 comment'), findsOneWidget,
        reason: 'THE defect: "1 comments"');
    expect(find.text('2 comments'), findsOneWidget);
  });

  testWidgets(
      'control: at 1x on 390 dp the badge is beside the name, and the count '
      'beside the reactions', (t) async {
    fitWindow(t, 390, 844 * 3, 1.0);
    await showFeed(t);
    final name = t.getRect(find.text('Cora Lane-Whitfield'));
    final badge = t.getRect(find.text('Coach'));
    expect((name.center.dy - badge.center.dy).abs(), lessThan(2));
    expect(badge.left, greaterThanOrEqualTo(name.right - 0.5),
        reason: 'after the name, on its row');
    final picker = t.getRect(find.byType(ReactionPicker).first);
    final count = t.getRect(find.textContaining(RegExp(r'^1 comment')));
    expect(count.center.dy, inInclusiveRange(picker.top, picker.bottom),
        reason: 'beside the reactions, as before');
    expect(count.left, greaterThanOrEqualTo(picker.right - 0.5));
  });
}
