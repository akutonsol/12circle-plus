enum PostType { text, photo, progress, workout, achievement }
enum ReactionType { like, love, fire, clap, strong }

class PostReaction {
  final String userId;
  final ReactionType type;

  PostReaction({required this.userId, required this.type});
}

class PostComment {
  final String id;
  final String userId;
  final String userName;
  final String content;
  final DateTime createdAt;
  final int likes;
  bool isLiked;

  PostComment({
    required this.id,
    required this.userId,
    required this.userName,
    required this.content,
    required this.createdAt,
    required this.likes,
    this.isLiked = false,
  });
}

class CommunityPost {
  final String id;
  final String userId;
  final String userName;
  final String userRole;
  final String? userAvatar;
  final String content;
  final PostType type;
  final List<String> imageUrls;
  final List<PostReaction> reactions;
  final List<PostComment> comments;
  final DateTime createdAt;

  /// M25 · PS-I4-19: `created_at` exactly as the server sent it (null for a
  /// post built here). The feed's "Load more" cursor; a web DateTime keeps
  /// milliseconds only, so one rebuilt from [createdAt] could skip a post.
  final String? createdAtRaw;
  final String? groupId;
  final String? groupName;
  bool isLiked;

  /// 170's moderation_state as the server returned it. Another member's hidden
  /// post never reaches the app (row-level security); the AUTHOR still reads
  /// their own (CAP-1-1), and the card says it is hidden.
  final String moderationState;

  CommunityPost({
    required this.id,
    required this.userId,
    required this.userName,
    required this.userRole,
    this.userAvatar,
    required this.content,
    required this.type,
    required this.imageUrls,
    required this.reactions,
    required this.comments,
    required this.createdAt,
    this.createdAtRaw,
    this.groupId,
    this.groupName,
    this.isLiked = false,
    this.moderationState = 'visible',
  });

  /// Hidden by a moderator: only its author (and the Admin layer) can read it.
  bool get hiddenByModerators => moderationState != 'visible';

  /// The same post with [comments] instead.
  CommunityPost withComments(List<PostComment> comments) => CommunityPost(
        id: id, userId: userId, userName: userName, userRole: userRole,
        userAvatar: userAvatar, content: content, type: type,
        imageUrls: imageUrls, reactions: reactions, comments: comments,
        createdAt: createdAt, createdAtRaw: createdAtRaw,
        groupId: groupId, groupName: groupName,
        isLiked: isLiked, moderationState: moderationState,
      );

  int get likeCount => reactions.where((r) => r.type == ReactionType.like).length;
  int get fireCount => reactions.where((r) => r.type == ReactionType.fire).length;
  int get loveCount => reactions.where((r) => r.type == ReactionType.love).length;
}

class CommunityGroup {
  final String id;
  final String name;
  final String description;
  final String emoji;
  final int memberCount;
  final bool isJoined;

  CommunityGroup({
    required this.id,
    required this.name,
    required this.description,
    required this.emoji,
    required this.memberCount,
    required this.isJoined,
  });
}
