import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/community/presentation/community_screen.dart';
import 'package:circle_fitness/features/community/presentation/widgets/community_safety_sheets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// OD-33 / D-APP-3 · the community "…" menus. The "…" on a post was a no-op:
// there was no way to report a post or a member, block an author, or delete
// one's own post or comment (App Store guideline 1.2). The real CommunityScreen
// and PostCard against a fake PostgREST that answers as migrations 233/234 do.
//
// HOW TO SEE IT FAIL: put back c2bf035's post_card.dart (`onPressed: () {}`):
// every test that opens a menu finds no "Report post" / "Delete post".

const _me = '00000000-0000-4000-8000-00000000a11c';
const _sam = '00000000-0000-4000-8000-000000005a11';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp = DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/ 1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({'sub': _me, 'role': 'authenticated', 'exp': exp, 'aud': 'authenticated'})}.'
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

/// The server as 233/234 leave it, from this member's side.
class _Server extends http.BaseClient {
  late List<Map<String, Object?>> posts;
  late List<Map<String, Object?>> comments;
  late List<Map<String, Object?>> reasons;
  late List<Map<String, Object?>> blocks;
  final calls = <({String method, String target, Map<String, String> query, Object? body})>[];

  /// What report_community_content answers: 'created', 'duplicate' or 'error'.
  String reportAnswer = 'created';

  /// When true, a new comment is refused as 233's "comment on a readable post".
  bool commentsRefused = false;

  void reset() {
    posts = [
      {
        'id': 'p-sam',
        'user_id': _sam,
        'content': 'Hit a new deadlift PR today',
        'post_type': 'general',
        'image_urls': [],
        'moderation_state': 'visible',
        'created_at': '2026-11-12T09:00:00Z',
        'public_profiles': {'first_name': 'Sam', 'last_name': 'Rae', 'role': 'client'},
      },
      {
        'id': 'p-mine',
        'user_id': _me,
        'content': 'My own post',
        'post_type': 'general',
        'image_urls': [],
        'moderation_state': 'hidden',
        'created_at': '2026-11-11T09:00:00Z',
        'public_profiles': {'first_name': 'Me', 'last_name': 'Myself', 'role': 'client'},
      },
    ];
    comments = [
      {
        'id': 'c-sam', 'post_id': 'p-mine', 'user_id': _sam, 'content': 'Sam on mine',
        'created_at': '2026-11-11T10:00:00Z',
        'public_profiles': {'first_name': 'Sam', 'last_name': 'Rae'},
      },
      {
        'id': 'c-mine', 'post_id': 'p-sam', 'user_id': _me, 'content': 'Me on Sam',
        'created_at': '2026-11-12T10:00:00Z',
        'public_profiles': {'first_name': 'Me', 'last_name': 'Myself'},
      },
    ];
    reasons = [];
    blocks = [];
    calls.clear();
    reportAnswer = 'created';
    commentsRefused = false;
  }

  Iterable<({String method, String target, Map<String, String> query, Object? body})>
      to(String target) => calls.where((c) => c.target == target);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final segs = request.url.pathSegments;
    final target = segs.isEmpty ? '' : segs.last;
    final q = request.url.queryParameters;
    Object? body;
    if (request is http.Request && request.body.isNotEmpty) body = jsonDecode(request.body);
    calls.add((method: request.method, target: target, query: q, body: body));
    final get = request.method == 'GET';

    switch (target) {
      case 'community_posts' when get:
        return _json(posts, 200, request);
      case 'post_comments' when get:
        return _json(comments, 200, request);
      case 'post_comments':
        if (commentsRefused) {
          return _json({
            'code': '42501',
            'message': 'new row violates row-level security policy "comment on a readable post" for table "post_comments"',
            'details': null,
            'hint': null,
          }, 403, request);
        }
        return _json(null, 201, request);
      case 'content_report_reasons':
        return _json(reasons, 200, request);
      case 'report_community_content':
        if (reportAnswer == 'error') {
          return _json({'code': '08006', 'message': 'connection failure', 'details': null, 'hint': null},
              503, request);
        }
        return _json({'status': reportAnswer, 'report_id': 'r1'}, 200, request);
      case 'community_blocks' when get:
        return _json(blocks, 200, request);
      case 'community_blocks' when request.method == 'POST':
        blocks.add({...(body as Map).cast<String, Object?>(), 'created_at': '2026-12-01T00:00:00Z'});
        return _json(null, 201, request);
      case 'community_blocks' when request.method == 'DELETE':
        blocks.removeWhere((b) => 'eq.${b['blocked_id']}' == q['blocked_id']);
        return _json(null, 204, request);
      case 'public_profiles':
        return _json([
          {'id': _sam, 'first_name': 'Sam', 'last_name': 'Rae', 'role': 'client'},
          {'id': _me, 'first_name': 'Me', 'last_name': 'Myself', 'role': 'client'},
        ], 200, request);
      case 'delete_own_community_content':
        return _json('deleted', 200, request);
    }
    return _json([], 200, request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });

  Future<void> pumpFeed(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 2400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const ProviderScope(child: MaterialApp(home: CommunityScreen())));
    await t.pumpAndSettle();
    expect(find.text('Hit a new deadlift PR today'), findsOneWidget,
        reason: 'guard the premise: the feed loaded');
  }

  Future<void> openPostMenu(WidgetTester t, String postId) async {
    await t.tap(find.byKey(Key('post-actions-$postId')));
    await t.pumpAndSettle();
  }

  Future<void> showComments(WidgetTester t, int index) async {
    await t.tap(find.byIcon(Icons.chat_bubble_outline).at(index));
    await t.pumpAndSettle();
  }

  group('the post "…" menu', () {
    testWidgets('on another member\'s post: report it, report the member, block them — '
        'and no Delete', (t) async {
      await pumpFeed(t);
      await openPostMenu(t, 'p-sam');
      expect(find.text('Report post'), findsOneWidget);
      expect(find.text('Report Sam Rae'), findsOneWidget);
      expect(find.text('Block Sam Rae'), findsOneWidget);
      expect(find.text('Delete post'), findsNothing);
    });

    testWidgets('on my own post: Delete only (nothing to report or block)', (t) async {
      await pumpFeed(t);
      await openPostMenu(t, 'p-mine');
      expect(find.text('Delete post'), findsOneWidget);
      expect(find.text('Report post'), findsNothing);
      expect(find.textContaining('Block'), findsNothing);
    });
  });

  group('report', () {
    testWidgets('no categories yet (CAP-1-REASON): free text only; sent as myself, '
        'and I am thanked', (t) async {
      await pumpFeed(t);
      await openPostMenu(t, 'p-sam');
      await t.tap(find.text('Report post'));
      await t.pumpAndSettle();
      expect(find.text('Report this post'), findsOneWidget);
      expect(find.byType(RadioListTile<String>), findsNothing,
          reason: 'no category is invented while the owner has not chosen any');
      await t.enterText(find.byKey(const Key('report-details')), '  rude to me  ');
      await t.tap(find.text('Send report'));
      await t.pumpAndSettle();

      final rpc = server.to('report_community_content').single;
      expect(rpc.body, {
        'p_target_type': 'post',
        'p_target_id': 'p-sam',
        'p_reason_code': null,
        'p_reason': 'rude to me',
      });
      expect(find.text('Thanks. Your report was sent to the moderators.'), findsOneWidget);
      expect(find.text('Report this post'), findsNothing, reason: 'the sheet closed');
    });

    testWidgets('reporting again while my report is open says so (idempotent)', (t) async {
      server.reportAnswer = 'duplicate';
      await pumpFeed(t);
      await openPostMenu(t, 'p-sam');
      await t.tap(find.text('Report post'));
      await t.pumpAndSettle();
      await t.tap(find.text('Send report'));
      await t.pumpAndSettle();
      expect(find.text("You've already reported this. Your report is still open."),
          findsOneWidget);
    });

    testWidgets('a failed report keeps the sheet open, says so, and is recorded — '
        'never "sent"', (t) async {
      server.reportAnswer = 'error';
      await pumpFeed(t);
      await openPostMenu(t, 'p-sam');
      await t.tap(find.text('Report post'));
      await t.pumpAndSettle();
      await t.enterText(find.byKey(const Key('report-details')), 'spam');
      await t.tap(find.text('Send report'));
      await t.pumpAndSettle();
      expect(find.text('Report this post'), findsOneWidget, reason: 'still open');
      expect(find.textContaining("Couldn't send your report"), findsOneWidget);
      expect(find.textContaining('Thanks.'), findsNothing);
      expect(reported.map((f) => f.origin), contains('community.report'));
      // And it can be sent again from the same sheet, text kept.
      server.reportAnswer = 'created';
      await t.tap(find.text('Send report'));
      await t.pumpAndSettle();
      expect(server.to('report_community_content').last.body,
          containsPair('p_reason', 'spam'));
      expect(find.text('Thanks. Your report was sent to the moderators.'), findsOneWidget);
    });

    testWidgets('once the owner activates categories, one must be chosen and it is sent',
        (t) async {
      server.reasons = [
        {'code': 'spam', 'label': 'Spam or scam'},
        {'code': 'harassment', 'label': 'Harassment or bullying'},
      ];
      await pumpFeed(t);
      await openPostMenu(t, 'p-sam');
      await t.tap(find.text('Report Sam Rae'));
      await t.pumpAndSettle();
      expect(find.text('Report Sam Rae'), findsOneWidget);
      await t.tap(find.text('Send report'));
      await t.pumpAndSettle();
      expect(find.text('Choose a reason.'), findsOneWidget);
      expect(server.to('report_community_content'), isEmpty);
      await t.tap(find.text('Harassment or bullying'));
      await t.pumpAndSettle();
      await t.tap(find.text('Send report'));
      await t.pumpAndSettle();
      final body = server.to('report_community_content').single.body as Map;
      expect(body['p_target_type'], 'user');
      expect(body['p_target_id'], _sam);
      expect(body['p_reason_code'], 'harassment');
    });
  });

  group('block', () {
    testWidgets('blocking an author asks first, then removes their posts AND their '
        'comments from my feed', (t) async {
      await pumpFeed(t);
      await openPostMenu(t, 'p-sam');
      await t.tap(find.text('Block Sam Rae'));
      await t.pumpAndSettle();
      expect(find.text('Block Sam Rae?'), findsOneWidget);
      expect(find.textContaining('Coaching and messages are not affected'), findsOneWidget);
      await t.tap(find.text('Block'));
      await t.pumpAndSettle();

      final write = server.calls.where((c) => c.target == 'community_blocks' && c.method == 'POST').single;
      expect(write.body, {'blocker_id': _me, 'blocked_id': _sam});
      expect(find.text('Hit a new deadlift PR today'), findsNothing);
      await showComments(t, 0); // my own post is the only one left
      expect(find.text('Sam on mine'), findsNothing,
          reason: "Sam's comment on MY post goes too");
      expect(find.text('Sam Rae is blocked.'), findsOneWidget);
    });

    testWidgets('cancelling the confirmation blocks nobody', (t) async {
      await pumpFeed(t);
      await openPostMenu(t, 'p-sam');
      await t.tap(find.text('Block Sam Rae'));
      await t.pumpAndSettle();
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(server.to('community_blocks').where((c) => c.method == 'POST'), isEmpty);
      expect(find.text('Hit a new deadlift PR today'), findsOneWidget);
    });

    testWidgets('Blocked members lists them, and Unblock removes the block', (t) async {
      server.blocks = [
        {'blocker_id': _me, 'blocked_id': _sam, 'created_at': '2026-12-01T00:00:00Z'},
      ];
      await pumpFeed(t);
      await t.tap(find.byKey(const Key('blocked-members')));
      await t.pumpAndSettle();
      expect(find.text('Blocked members'), findsOneWidget);
      expect(
          find.descendant(
              of: find.byType(BlockedMembersSheet), matching: find.text('Sam Rae')),
          findsOneWidget);
      await t.tap(find.text('Unblock'));
      await t.pumpAndSettle();
      final del = server.calls.where((c) => c.target == 'community_blocks' && c.method == 'DELETE').single;
      expect(del.query, {'blocker_id': 'eq.$_me', 'blocked_id': 'eq.$_sam'});
      expect(find.text("You haven't blocked anyone."), findsOneWidget);
    });
  });

  testWidgets('Members tab: report or block a member from their "…"; none on myself',
      (t) async {
    await pumpFeed(t);
    await t.tap(find.text('Members'));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('member-actions-$_me')), findsNothing);
    await t.tap(find.byKey(const Key('member-actions-$_sam')));
    await t.pumpAndSettle();
    expect(find.text('Report Sam Rae'), findsOneWidget);
    expect(find.text('Block Sam Rae'), findsOneWidget);
  });

  group('delete own', () {
    testWidgets('deleting my post asks first, goes through the server path, and the '
        'post leaves the feed', (t) async {
      await pumpFeed(t);
      await openPostMenu(t, 'p-mine');
      await t.tap(find.text('Delete post'));
      await t.pumpAndSettle();
      expect(find.text('Delete this post?'), findsOneWidget);
      await t.tap(find.text('Delete'));
      await t.pumpAndSettle();
      expect(server.to('delete_own_community_content').single.body,
          {'p_target_type': 'post', 'p_target_id': 'p-mine'});
      expect(find.text('My own post'), findsNothing);
      expect(find.text('Post deleted.'), findsOneWidget);
      expect(server.calls.where((c) => c.target == 'community_posts' && c.method == 'DELETE'),
          isEmpty, reason: 'never a direct DELETE (soft by default, NEW-MOD-RETENTION)');
    });

    testWidgets('my comment: Delete; another\'s comment: Report and Block', (t) async {
      await pumpFeed(t);
      await showComments(t, 0); // Sam's post: my comment on it
      await t.tap(find.byKey(const Key('comment-actions-c-mine')));
      await t.pumpAndSettle();
      expect(find.text('Report comment'), findsNothing);
      await t.tap(find.text('Delete comment'));
      await t.pumpAndSettle();
      await t.tap(find.text('Delete'));
      await t.pumpAndSettle();
      expect(server.to('delete_own_community_content').single.body,
          {'p_target_type': 'comment', 'p_target_id': 'c-mine'});
      expect(find.text('Me on Sam'), findsNothing);

      await showComments(t, 1); // my post: Sam's comment on it
      await t.tap(find.byKey(const Key('comment-actions-c-sam')));
      await t.pumpAndSettle();
      expect(find.text('Report comment'), findsOneWidget);
      expect(find.text('Block Sam Rae'), findsOneWidget);
      expect(find.text('Delete comment'), findsNothing);
    });
  });

  group('after moderation', () {
    testWidgets('my own hidden post says it is hidden and only I can see it (CAP-1-1)',
        (t) async {
      await pumpFeed(t);
      expect(find.byKey(const Key('post-hidden-banner')), findsOneWidget);
      expect(find.text('Hidden by a moderator. Only you can see this post.'), findsOneWidget);
    });

    testWidgets('commenting on a post that was hidden/deleted meanwhile says it is gone, '
        'drops it, and does not crash', (t) async {
      server.commentsRefused = true;
      await pumpFeed(t);
      await showComments(t, 0);
      await t.enterText(find.byType(TextField).first, 'still there?');
      await t.tap(find.byIcon(Icons.send));
      await t.pumpAndSettle();
      expect(find.text('This post is no longer available.'), findsOneWidget);
      expect(find.text('Hit a new deadlift PR today'), findsNothing);
      expect(t.takeException(), isNull);
    });
  });
}
