import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/data/score_service.dart';
import 'package:circle_fitness/features/community/data/community_service.dart';
import 'package:circle_fitness/features/community/data/live_community_service.dart';
import 'package:circle_fitness/features/community/data/models/post_model.dart';
import 'package:circle_fitness/features/community/domain/community_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 25 · W7 · PS-I4-19 (REVIEW_I4_PAGINATION_STORAGE I4-19): the
// community feed's "Load more" cursor is the last post's `created_at` AS THE
// SERVER SENT IT.
//
// It was rebuilt from `DateTime.parse(created_at)`. Postgres keeps
// microseconds; a web build's DateTime keeps milliseconds only, so there the
// rebuilt cursor ("...10:00:00.123Z") is not the last post's time
// ("...10:00:00.123456+00:00"), and a post made in the same millisecond but
// earlier fails both `created_at.lt` and `created_at.eq` and is never shown.
// The row's string is now kept on the post (CommunityPost.createdAtRaw) and
// used verbatim; a post built here (createPost, the demo service) has none
// and keeps the rebuilt form.
//
// The VM keeps microseconds, so under `flutter test` the rebuilt and the raw
// cursor name the same instant: these tests pin the REQUEST (the cursor is
// the server's string, verbatim, also after a reaction or a hidden author
// rebuilt the post), which is what the web build relies on. Nothing shown
// changes.
//
// M26 · W5 · M25-TIA-16 (c): so on the VM "THE defect" fails on the textual
// form only: the rebuilt cursor ends `Z` where the server sent `+00:00`. A
// lib that rebuilt the cursor and wrote `+00:00` would pass here and still
// lose the web build's microseconds; the millisecond loss itself is not
// reproduced under `flutter test`.
//
// MOCKED: a signed-in Supabase (support/row_checking_postgrest.dart); the
// feed GETs are recorded.
// HOW TO SEE IT FAIL: post_model.dart, live_community_service.dart and
// community_provider.dart from cplus-run/mission25/impl/W7/before/
// (logs/PS-I4-19_before.log).

const _uid = '00000000-0000-4000-8000-00000000a019';
const _raw = '2026-12-01T10:00:00.123456+00:00';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);
  final feedReads = <Uri>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.method == 'GET' &&
        request.url.path.endsWith('/community_posts')) {
      feedReads.add(request.url);
    }
    return super.send(request);
  }
}

/// A full first page, newest first; the last (oldest) one is at [last].
List<Map<String, Object?>> _page(String last) => [
      for (var i = communityFeedPageSize - 1; i >= 0; i--)
        {
          'id': 'p${i.toString().padLeft(2, '0')}',
          'user_id': 'author-1',
          'content': 'post $i',
          'post_type': 'general',
          'created_at': i == 0
              ? last
              : '2026-12-01T10:${i.toString().padLeft(2, '0')}:00+00:00',
          'public_profiles': {'first_name': 'Ana'},
        },
    ];

String _cursor(String at) =>
    '(created_at.lt.$at,and(created_at.eq.$at,id.lt.p00))';

void main() {
  final server = _Server();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.feedReads.clear();
    server.reads['community_posts'] = _page(_raw);
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  Future<PostNotifier> loaded() async {
    final n = PostNotifier(
        LiveCommunityService(), CommunityService(), ScoreService());
    addTearDown(n.dispose);
    for (var i = 0; i < 50 && !n.state.hasValue; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(n.state.valueOrNull, hasLength(communityFeedPageSize),
        reason: 'premise: a full first page');
    expect(n.hasMore, isTrue, reason: 'premise');
    return n;
  }

  String? lastCursor() => server.feedReads.last.queryParameters['or'];

  test(
      'THE defect: the next page is read after the last post\'s created_at as '
      'the server sent it, verbatim', () async {
    final svc = LiveCommunityService();
    final first = await svc.getPosts();
    expect(first.last.id, 'p00', reason: 'premise');
    await svc.getPosts(before: first.last);
    expect(server.feedReads, hasLength(2), reason: 'premise');
    expect(lastCursor(), _cursor(_raw),
        reason: 'PS-I4-19: the cursor was rebuilt from a DateTime');
  });

  test('THE defect: a reaction on the last post keeps its cursor', () async {
    final n = await loaded();
    await n.toggleReaction('p00', ReactionType.like);
    expect(n.state.valueOrNull!.last.isLiked, isTrue, reason: 'premise');
    await n.loadMore();
    expect(lastCursor(), _cursor(_raw),
        reason: 'the post rebuilt for the reaction lost the server string');
  });

  test(
      'THE defect: a post rebuilt without a hidden author\'s comments keeps '
      'its cursor', () async {
    final n = await loaded();
    n.hideAuthor('someone-else');
    await n.loadMore();
    expect(lastCursor(), _cursor(_raw),
        reason: 'withComments lost the server string');
  });

  test('CONTROL: a time already in the rebuilt form reads the same cursor',
      () async {
    const z = '2026-12-01T10:00:00.123456Z';
    server.reads['community_posts'] = _page(z);
    final n = await loaded();
    await n.loadMore();
    expect(lastCursor(), _cursor(z));
  });
}
