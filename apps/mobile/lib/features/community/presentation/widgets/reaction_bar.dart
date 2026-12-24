import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../../core/theme/app_theme.dart';
import '../../data/models/post_model.dart';
import 'reaction_picker.dart';

class ReactionBar extends StatelessWidget {
  final CommunityPost post;
  /// Kept: the heart in the action row below still means `like`.
  final VoidCallback onLike;

  /// FIT-065/066: any of the five.
  final ValueChanged<ReactionType> onReact;
  final VoidCallback onComment;
  final VoidCallback onShare;

  const ReactionBar({
    super.key,
    required this.post,
    required this.onLike,
    required this.onReact,
    required this.onComment,
    required this.onShare,
  });

  @override
  Widget build(BuildContext context) {
    final commentCount = post.comments.length;

    return Column(
      children: [
        Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            // M17 · UX-15: the count stays beside the reactions while it takes
            // at most 40% of the row; otherwise it goes under them, on the
            // right (unbounded beside them it overflowed from 2×, and
            // squeezed the reactions).
            child: LayoutBuilder(builder: (context, box) {
              // FIT-065/066. This was `_buildReactionEmoji()` — bare emoji
              // and a bare integer, which a screen reader reads as emoji
              // characters and a number, saying nothing about what they
              // are. The picker names each one and makes all five
              // reachable; only `like` could be written before.
              final picker = ReactionPicker(
                reactions: post.reactions,
                // The reactions carry real user ids, so 'me' never
                // marked the one I left once the feed had loaded.
                uid: Supabase.instance.client.auth.currentUser?.id,
                onReact: onReact,
              );
              if (commentCount == 0) return picker;
              final label = commentCount == 1 ? '1 comment' : '$commentCount comments';
              final count = Text(label, textAlign: TextAlign.end, style: _countStyle);
              final beside = _lineWidth(context, label, _countStyle) <= box.maxWidth * 0.4;
              if (beside) {
                return Row(children: [
                  Expanded(child: picker),
                  const SizedBox(width: 8),
                  count,
                ]);
              }
              return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                picker,
                const SizedBox(height: 6),
                count,
              ]);
            }),
          ),
        const Divider(color: AppColors.surfaceDarkElevated, height: 1),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              Expanded(child: _buildActionButton(
                icon: post.isLiked ? Icons.favorite : Icons.favorite_border,
                label: post.isLiked ? 'Liked' : 'Like',
                color: post.isLiked ? AppColors.error : AppColors.textSecondary,
                onTap: onLike,
              )),
              Expanded(child: _buildActionButton(
                icon: Icons.chat_bubble_outline,
                label: 'Comment',
                color: AppColors.textSecondary,
                onTap: onComment,
              )),
              Expanded(child: _buildActionButton(
                icon: Icons.share_outlined,
                label: 'Share',
                color: AppColors.textSecondary,
                onTap: onShare,
              )),
            ],
          ),
        ),
      ],
    );
  }


  static const _countStyle = TextStyle(color: AppColors.textSecondary, fontSize: 13);

  /// How wide [text] is on one line, as it will be drawn (style and scale).
  static double _lineWidth(BuildContext context, String text, TextStyle style) {
    final p = TextPainter(
        text: TextSpan(text: text,
            style: DefaultTextStyle.of(context).style.merge(style)),
        textDirection: TextDirection.ltr,
        textScaler: MediaQuery.textScalerOf(context))
      ..layout();
    final w = p.width;
    p.dispose();
    return w;
  }

  // Mission 16 (with COM-9): the label is cut short rather than overflow on
  // a narrow phone (at 320 pt "Comment" overflowed by 29 px).
  Widget _buildActionButton({required IconData icon, required String label, required Color color, required VoidCallback onTap}) {
    return GestureDetector(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: color, size: 20),
            const SizedBox(width: 6),
            Flexible(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.w500)),
            ),
          ],
        ),
      ),
    );
  }
}
