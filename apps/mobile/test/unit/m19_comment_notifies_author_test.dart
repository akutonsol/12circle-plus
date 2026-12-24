import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/community/data/live_community_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// M19 sweep G (test gap) · a comment notifies the post's author (COM-002):
// exactly one `community` notification, to the author, after the comment is
// stored, and none on one's own post. The order and the identity guard were
// tested (community_comments_read_in_order_test.dart,
// community_drafts_keep_their_owner_test.dart); the positive path was not.

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
  });

  tearDown(resetFailureSink);

  void postBy(String author) => server.rows['community_posts'] = {
        memberA: [
          {'user_id': author}
        ],
      };

  test("a comment on another member's post notifies its author, once",
      () async {
    postBy(memberB);
    await LiveCommunityService().addComment('p1', 'Great work');
    final comment = server.writes('post_comments').single.row;
    expect(comment['post_id'], 'p1');
    expect(comment['user_id'], memberA);
    final notes = server.writes('notifications').toList();
    expect(notes, hasLength(1));
    expect(notes.single.row['recipient_id'], memberB);
    expect(notes.single.row['type'], 'community');
    expect(notes.single.row['read'], false);
    expect(notes.single.who, memberA, reason: 'sent as the commenter');
    expect(server.seen.indexWhere((r) => r.target == 'post_comments'),
        lessThan(server.seen.indexWhere((r) => r.target == 'notifications')),
        reason: 'the author is told after the comment is stored');
    expect(reported, isEmpty);
  });

  test('a comment on your own post notifies no one', () async {
    postBy(memberA);
    await LiveCommunityService().addComment('p1', 'Adding a note');
    expect(server.writes('post_comments'), hasLength(1));
    expect(server.writes('notifications'), isEmpty);
    expect(reported, isEmpty);
  });

  test('a post that cannot be read (gone, or hidden) notifies no one',
      () async {
    await LiveCommunityService().addComment('p1', 'Late reply');
    expect(server.writes('post_comments'), hasLength(1));
    expect(server.writes('notifications'), isEmpty);
    expect(reported, isEmpty);
  });
}
