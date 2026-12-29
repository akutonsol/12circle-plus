import 'dart:async' show Zone, runZoned;

import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/utils/read_all_rows.dart';
import 'models/post_model.dart';
import '../domain/post_type_choice.dart';
import '../domain/reaction_choice.dart';
import '../domain/community_safety.dart';
import '../../notifications/data/notification_service.dart';

/// How a group leave ended — see [LiveCommunityService.leaveGroupOutcome].
enum GroupLeave { left, noRow, failed }

/// M34 · EA · the error ONE join or leave recorded. Each call through
/// [LiveCommunityService.joinGroupWithError] or
/// [LiveCommunityService.leaveGroupWithError] has its own, carried in its
/// zone, so a join or leave on another group, on the wire at the same time,
/// is never read as this one's.
final class _OwnError {
  Object? error;
}

final _ownErrorKey = Object();

/// How many posts the community feed reads at a time (N5). "Load more posts"
/// reads the next page, older than the last post shown.
const communityFeedPageSize = 30;

class LiveCommunityService {
  final _db = Supabase.instance.client;

  /// The newest [limit] posts -- or, with [before] (the last post shown), the
  /// [limit] posts that come right after it in the feed.
  ///
  /// N5 (core follow-ups 2026-12-03): the feed was the newest 30 and nothing
  /// older could be reached, and every comment of those posts came back in ONE
  /// read, which the server's 1000-row cap cut short silently. The feed is
  /// paged now by a cursor on (created_at, id) -- newest first, ties broken by
  /// id so no post is skipped or shown twice between pages -- and the reactions
  /// and comments of each page are read for that page's posts only, in chunks.
  Future<List<CommunityPost>> getPosts(
      {int limit = communityFeedPageSize, CommunityPost? before}) async {
    final uid = _db.auth.currentUser?.id;
    var query = _db
        .from('community_posts')
        .select('*, public_profiles!user_id(id, first_name, last_name, role, avatar_url)');
    if (before != null) {
      // M25 · PS-I4-19: the server's own string, verbatim (see createdAtRaw).
      final at = before.createdAtRaw ?? before.createdAt.toUtc().toIso8601String();
      query = query.or('created_at.lt.$at,and(created_at.eq.$at,id.lt.${before.id})');
    }
    final data = await query
        .order('created_at', ascending: false)
        .order('id', ascending: false)
        .limit(limit);

    if ((data as List).isEmpty) return [];

    final postIds = data.map((p) => p['id'] as String).toList();

    // Every row past the server's per-read cap (`max_rows`, which cuts a
    // read short WITHOUT an error), paged by readAllRows. M24 · REVIEW_W
    // W-R3: its repeated-page guard stops a server that answers a later
    // offset with the same page, which this file's own pager read forever.
    final reactions = await readAllRows(() => _db
        .from('post_reactions')
        .select()
        .inFilter('post_id', postIds)
        .order('id', ascending: true));

    final comments = await readAllRows(() => _db
        .from('post_comments')
        .select('*, public_profiles!user_id(first_name, last_name)')
        .inFilter('post_id', postIds)
        // Oldest first, stated (C-APP-11): postgrest-dart orders DESCENDING
        // when `ascending` is omitted, so each thread read newest first.
        .order('created_at', ascending: true)
        .order('id', ascending: true));

    return data.map<CommunityPost>((p) {
      final profile = p['public_profiles'] as Map<String, dynamic>? ?? {};
      final fn = profile['first_name'] as String? ?? '';
      final ln = profile['last_name'] as String? ?? '';
      final postId = p['id'] as String;
      final postReactions = reactions.where((r) => r['post_id'] == postId).toList();
      final postComments = comments.where((c) => c['post_id'] == postId).toList();

      return CommunityPost(
        id: postId,
        userId: p['user_id'] as String,
        userName: '$fn $ln'.trim().isEmpty ? 'Member' : '$fn $ln'.trim(),
        userRole: profile['role'] as String? ?? 'client',
        content: p['content'] as String,
        type: _parseType(p['post_type'] as String? ?? 'general'),
        imageUrls: List<String>.from(p['image_urls'] as List? ?? []),
        isLiked: postReactions.any((r) => r['user_id'] == uid && r['reaction_type'] == 'like'),
        reactions: postReactions.map((r) => PostReaction(
          userId: r['user_id'] as String,
          type: _parseReaction(r['reaction_type'] as String? ?? 'like'),
        )).toList(),
        comments: postComments.map((c) {
          final cp = c['public_profiles'] as Map<String, dynamic>? ?? {};
          return PostComment(
            id: c['id'] as String,
            userId: c['user_id'] as String,
            userName: '${cp['first_name'] ?? ''} ${cp['last_name'] ?? ''}'.trim(),
            content: c['content'] as String,
            createdAt: DateTime.parse(c['created_at'] as String),
            likes: 0,
            isLiked: false,
          );
        }).toList(),
        createdAt: DateTime.parse(p['created_at'] as String),
        createdAtRaw: p['created_at'] as String,
        moderationState: p['moderation_state'] as String? ?? 'visible',
      );
    }).toList();
  }

  Future<CommunityPost> createPost(String content, {String postType = 'general', List<String> imageUrls = const []}) async {
    final uid = _db.auth.currentUser?.id;
    if (uid == null) throw Exception('Not authenticated');
    final row = await _db.from('community_posts').insert({
      'user_id': uid,
      'content': content,
      'post_type': postType,
      'image_urls': imageUrls,
    }).select('*, public_profiles!user_id(id, first_name, last_name, role)').single();
    final profile = row['public_profiles'] as Map<String, dynamic>? ?? {};
    return CommunityPost(
      id: row['id'] as String,
      userId: uid,
      userName: '${profile['first_name'] ?? ''} ${profile['last_name'] ?? ''}'.trim(),
      userRole: profile['role'] as String? ?? 'client',
      content: content,
      type: _parseType(postType),
      imageUrls: imageUrls,
      isLiked: false,
      reactions: [],
      comments: [],
      createdAt: DateTime.now(),
    );
  }

  /// Writes the signed-in member's reaction to [postId] and answers the write
  /// it SENT: insert, remove or change, chosen from the row it read first
  /// (null: signed out, nothing written). The remove and the change are sent
  /// without asking for the rows back, so this does not confirm what they
  /// did to the stored row.
  ///
  /// M33 · PK-2 (D1): the caller applies THIS absolutely. It toggled the row
  /// on screen relative to what it showed, and a feed re-read that ran after
  /// the write committed but answered before it already showed the result:
  /// the toggle then flipped it to the opposite of what the server holds.
  Future<ReactionWrite?> toggleReaction(
      String postId, String reactionType) async {
    final uid = _db.auth.currentUser?.id;
    if (uid == null) return null;
    final existing = await _db
        .from('post_reactions')
        .select()
        .eq('post_id', postId)
        .eq('user_id', uid)
        .maybeSingle();
    // P0-FL-59e · the reaction is that member's; nothing is written as another.
    if (_db.auth.currentUser?.id != uid) {
      throw StateError('reaction: the signed-in account changed');
    }
    final write = reactionWriteFor(
      existingType: existing?['reaction_type'] as String?,
      chosen: parseReactionType(reactionType),
    );
    switch (write) {
      case ReactionWrite.insert:
        await _db.from('post_reactions').insert({
          'post_id': postId,
          'user_id': uid,
          'reaction_type': reactionType,
        });
      case ReactionWrite.remove:
        await _db.from('post_reactions').delete().eq('id', existing!['id']);
      case ReactionWrite.change:
        // This used to fall into the delete branch, so switching from Like to
        // Fire removed the Like and left nothing — and UNIQUE(post_id,
        // user_id) means an insert could not have replaced it either.
        await _db.from('post_reactions')
            .update({'reaction_type': reactionType})
            .eq('id', existing!['id']);
    }
    return write;
  }

  Future<void> addComment(String postId, String content) async {
    final uid = _db.auth.currentUser?.id;
    // Thrown, as in createPost: a comment never sent is not one that was.
    if (uid == null) throw Exception('Not authenticated');
    await _db.from('post_comments').insert({
      'post_id': postId,
      'user_id': uid,
      'content': content,
    });
    // Notify the post author of the new comment (COM-002).
    // P0-FL-59e · as the member who commented, or not at all.
    bool stillSignedIn() {
      if (_db.auth.currentUser?.id == uid) return true;
      reportError('community.addComment.identity',
          StateError('comment notification: the signed-in account changed'));
      return false;
    }

    if (!stillSignedIn()) return;
    try {
      final post = await _db
          .from('community_posts')
          .select('user_id')
          .eq('id', postId)
          .maybeSingle();
      final authorId = post?['user_id'] as String?;
      if (authorId != null && authorId != uid) {
        if (!stillSignedIn()) return;
        await NotificationService().notifyUser(
          recipientId: authorId,
          type: 'community',
          title: 'New Comment',
          body: 'Someone commented on your post.',
        );
      }
    } catch (e, st) {
      // Best effort: the comment is saved. Recorded.
      reportError('community.addComment.notify', e, st);
    }
  }

  // ── OD-33 · report, block, delete own (migrations 233/234) ─────────────────

  /// Reports a post, a comment or a member, as the signed-in member. Idempotent
  /// while a report is open: a second report of the same thing answers
  /// [ReportOutcome.duplicate]. The server checks everything (the target exists
  /// and is not the caller's own, the reason is an active one, the text fits).
  Future<ReportOutcome> report(ReportTarget target, String targetId,
      {String? reasonCode, String? details}) async {
    if (_db.auth.currentUser?.id == null) throw Exception('Not authenticated');
    final text = details?.trim();
    final answer = await _db.rpc('report_community_content', params: {
      'p_target_type': reportTargetWire(target),
      'p_target_id': targetId,
      'p_reason_code': reasonCode,
      'p_reason': (text == null || text.isEmpty) ? null : text,
    });
    return reportOutcomeFrom(answer);
  }

  /// The report categories the member may pick: ACTIVE rows only (the table's
  /// own read policy). Empty while CAP-1-REASON is undecided. A failed read
  /// propagates: the sheet says so rather than offering nothing.
  Future<List<ReportReason>> reportReasons() async {
    final rows = await _db
        .from('content_report_reasons')
        .select('code, label')
        .order('sort_order', ascending: true);
    return [
      for (final r in rows)
        ReportReason(r['code'] as String, r['label'] as String),
    ];
  }

  /// Blocks [memberId] for the signed-in member. Blocking twice is one block.
  Future<void> blockMember(String memberId) async {
    final uid = _db.auth.currentUser?.id;
    if (uid == null) throw Exception('Not authenticated');
    await _db.from('community_blocks').upsert(
      {'blocker_id': uid, 'blocked_id': memberId},
      onConflict: 'blocker_id,blocked_id',
      ignoreDuplicates: true,
    );
  }

  /// Removes the signed-in member's block of [memberId].
  Future<void> unblockMember(String memberId) async {
    final uid = _db.auth.currentUser?.id;
    if (uid == null) throw Exception('Not authenticated');
    await _db
        .from('community_blocks')
        .delete()
        .eq('blocker_id', uid)
        .eq('blocked_id', memberId);
  }

  /// The members the signed-in member has blocked, newest first, with display
  /// names from public_profiles (a member who left shows as "Member").
  Future<List<BlockedMember>> blockedMembers() async {
    final uid = _db.auth.currentUser?.id;
    if (uid == null) return const [];
    final rows = List<Map<String, dynamic>>.from(await _db
        .from('community_blocks')
        .select('blocked_id, created_at')
        .eq('blocker_id', uid)
        .order('created_at', ascending: false));
    if (rows.isEmpty) return const [];
    final ids = [for (final r in rows) r['blocked_id'] as String];
    final profiles = List<Map<String, dynamic>>.from(await _db
        .from('public_profiles')
        .select('id, first_name, last_name')
        .inFilter('id', ids));
    String nameOf(String id) {
      final p = profiles.where((p) => p['id'] == id);
      if (p.isEmpty) return 'Member';
      final n = '${p.first['first_name'] ?? ''} ${p.first['last_name'] ?? ''}'.trim();
      return n.isEmpty ? 'Member' : n;
    }
    return [for (final id in ids) BlockedMember(id, nameOf(id))];
  }

  /// The author deletes their own post or comment (delete_own_community_content).
  /// Soft or hard is the server's (NEW-MOD-RETENTION); either way it is gone
  /// for every member.
  Future<void> deleteOwn(ReportTarget target, String id) async {
    if (target == ReportTarget.user) {
      throw ArgumentError('only a post or a comment can be deleted');
    }
    await _db.rpc('delete_own_community_content', params: {
      'p_target_type': reportTargetWire(target),
      'p_target_id': id,
    });
  }

  /// The real groups, A–Z. **A failed read propagates**: it answered `[]`,
  /// which `liveGroupsProvider` then replaced with five sample groups
  /// ("Transformation Squad · 248 members"…) whose ids are not rows, so a
  /// member was shown invented groups and a Join on one failed in silence.
  Future<List<CommunityGroup>> getGroups() async {
    {
      final uid = _db.auth.currentUser?.id;
      final data = await _db
          .from('community_groups')
          .select()
          // A–Z, stated: a bare `order()` is descending in postgrest-dart.
          .order('name', ascending: true);
      // Mission 16 · COM-3: every membership, paged in a stated order. One
      // read is cut at the server's row cap without an error, so past 1000
      // memberships the counts stopped and a member's own could be missed
      // (shown as not joined, offering a Join that is already done).
      // `id` is read so readAllRows can tell a repeated page (M24 · W-R3).
      final members = await readAllRows(() => _db
          .from('community_group_members')
          .select('id, group_id, user_id')
          .order('id', ascending: true));
      final myIds = uid == null
          ? <String>{}
          : members.where((m) => m['user_id'] == uid).map((m) => m['group_id'] as String).toSet();
      return (data as List).map<CommunityGroup>((g) {
        final gid = g['id'] as String;
        final count = members.where((m) => m['group_id'] == gid).length;
        return CommunityGroup(
          id: gid,
          name: g['name'] as String,
          description: g['description'] as String? ?? '',
          emoji: g['emoji'] as String? ?? '💪',
          memberCount: count,
          isJoined: myIds.contains(gid),
        );
      }).toList();
    }
  }

  /// Records [e] as the failure of the join or leave running in this zone
  /// (see [_withOwnError]); outside one, no caller is asking.
  void _recordOwnError(Object e) {
    final slot = Zone.current[_ownErrorKey];
    if (slot is _OwnError) slot.error = e;
  }

  /// Runs [send] with a slot of its own for the error it records.
  Future<({T value, Object? error})> _withOwnError<T>(
      Future<T> Function() send) async {
    final slot = _OwnError();
    final value = await runZoned(send, zoneValues: {_ownErrorKey: slot});
    return (value: value, error: slot.error);
  }

  /// [joinGroup], with the error of THIS join when it failed (null after a
  /// join, or when nothing was sent), so the caller can tell a lost answer —
  /// which may have stored the membership — from a refusal. M33 · PK-2 (D2).
  ///
  /// M34 · EA: this was one `lastJoinError` field shared by every join of the
  /// account; joins on two groups can be on the wire at once, and one read
  /// the other's error.
  ///
  /// An override of [joinGroup] or [leaveGroupOutcome] cannot record an error
  /// (the slot is private), so a failure from an override comes back with a
  /// null error and is treated as an answered refusal: no re-read. M34 · F-2.
  Future<({bool ok, Object? error})> joinGroupWithError(String groupId) async {
    final r = await _withOwnError(() => joinGroup(groupId));
    return (ok: r.value, error: r.value ? null : r.error);
  }

  /// [leaveGroupOutcome], with the error of THIS leave when it answered
  /// [GroupLeave.failed] (null otherwise, or when nothing was sent). As
  /// [joinGroupWithError]; it replaces the shared `lastLeaveError`.
  Future<({GroupLeave outcome, Object? error})> leaveGroupWithError(
      String groupId) async {
    final r = await _withOwnError(() => leaveGroupOutcome(groupId));
    return (
      outcome: r.value,
      error: r.value == GroupLeave.failed ? r.error : null,
    );
  }

  Future<bool> joinGroup(String groupId) async {
    try {
      final uid = _db.auth.currentUser?.id;
      if (uid == null) return false;
      try {
        await _db.from('community_group_members')
            .insert({'group_id': groupId, 'user_id': uid});
      } on PostgrestException catch (e) {
        // 23505 unique_violation: the membership row is already there. Read
        // from the error CODE — searching the message text also took any
        // failure that merely mentioned "duplicate" or "unique" as a join.
        if (e.code == '23505') return true; // already joined
        rethrow;
      }
      return true;
    } catch (e, st) {
      // P0-FL-10 L2 · the caller still says "Couldn't join"; the cause is
      // recorded instead of dropped.
      reportError('community.joinGroup', e, st, {'group_id': groupId});
      _recordOwnError(e);
      return false;
    }
  }

  /// True only when a membership row was actually removed. The delete asks
  /// for the removed rows back: RLS filters a delete it does not allow to
  /// zero rows with no error, so "no error" alone reported "left" while the
  /// member was still in the group (P0-FL-10 L1).
  Future<bool> leaveGroup(String groupId) async {
    return await leaveGroupOutcome(groupId) == GroupLeave.left;
  }

  /// [leaveGroup] with the reason a leave did not happen:
  /// [GroupLeave.noRow] — the request went through and removed nothing (no
  /// longer a member, e.g. left on another device, or RLS refused it), so the
  /// list on screen is stale; [GroupLeave.failed] — the request itself failed
  /// (recorded).
  Future<GroupLeave> leaveGroupOutcome(String groupId) async {
    try {
      final uid = _db.auth.currentUser?.id;
      if (uid == null) return GroupLeave.failed;
      final removed = await _db
          .from('community_group_members')
          .delete()
          .eq('group_id', groupId)
          .eq('user_id', uid)
          .select('id');
      return (removed as List).isNotEmpty ? GroupLeave.left : GroupLeave.noRow;
    } catch (e, st) {
      reportError('community.leaveGroup', e, st, {'group_id': groupId});
      _recordOwnError(e);
      return GroupLeave.failed;
    }
  }

  // Was a three-arm switch that sent `photo` and `workout` to `text`, so two
  // of the five enum values could not survive a write-and-read. One mapping,
  // shared with the UI — see `post_type_choice.dart`.
  PostType _parseType(String t) => parsePostType(t);

  ReactionType _parseReaction(String r) => switch (r) {
    'fire' => ReactionType.fire,
    'love' => ReactionType.love,
    'clap' => ReactionType.clap,
    'strong' => ReactionType.strong,
    _ => ReactionType.like,
  };
}
