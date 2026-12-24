import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_animate/flutter_animate.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/animations/app_animations.dart';
import '../../auth/domain/auth_provider.dart';
import '../domain/challenge_provider.dart';
import '../data/models/challenge_model.dart';
import 'widgets/leaderboard_tile.dart';
import '../../../core/widgets/line_width.dart';
import '../../../core/widgets/spread_wrap.dart';

class ChallengeDetailScreen extends ConsumerWidget {
  const ChallengeDetailScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final challenge = ref.watch(selectedChallengeProvider);
    if (challenge == null) {
      return const Scaffold(backgroundColor: AppColors.bgDark,
          body: Center(child: Text('No challenge selected', style: TextStyle(color: AppColors.white))));
    }

    return Scaffold(
      backgroundColor: AppColors.bgDark,
      body: CustomScrollView(
        slivers: [
          SliverAppBar(
            backgroundColor: AppColors.bgDark,
            // M17 · UX-31: as tall as the header it holds (220 dp when that
            // fits, as before): a long name or large text overflowed it.
            expandedHeight: _headerHeight(context, challenge),
            pinned: true,
            leading: IconButton(
              icon: const Icon(Icons.arrow_back, color: AppColors.white),
              tooltip: 'Back',
              onPressed: () => context.pop(),
            ),
            flexibleSpace: FlexibleSpaceBar(
              background: Container(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [AppColors.purple.withValues(alpha: 0.8), AppColors.bgDark],
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                  ),
                ),
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: _headerPad),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const SizedBox(height: 40),
                        Text(challenge.emoji, style: _emojiStyle)
                            .animate().scale(duration: 400.ms, curve: Curves.elasticOut),
                        const SizedBox(height: 8),
                        Text(challenge.title,
                            style: _titleStyle,
                            textAlign: TextAlign.center),
                        // M18 BK-9: live challenges carry no coach name;
                        // "by " is not drawn without one.
                        if (challenge.coachName.isNotEmpty)
                          Text('by ${challenge.coachName}',
                              style: _coachStyle,
                              textAlign: TextAlign.center),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      _buildStatCard('${challenge.participantCount}', 'Participants', Icons.people_outline),
                      const SizedBox(width: 12),
                      _buildStatCard('${challenge.daysLeft > 0 ? challenge.daysLeft : 0}', 'Days Left', Icons.schedule),
                      const SizedBox(width: 12),
                      _buildStatCard('${(challenge.progressPercent * 100).toInt()}%', 'My Progress', Icons.trending_up),
                    ],
                  ).animate(delay: 200.ms).fadeIn(duration: 400.ms),
                  const SizedBox(height: 24),
                  if (challenge.isJoined && challenge.status == ChallengeStatus.active) ...[
                    const Text('Your Progress', style: TextStyle(color: AppColors.white, fontSize: 16, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: AppColors.surfaceDark,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: AppColors.purple.withValues(alpha: 0.3)),
                      ),
                      child: Column(
                        children: [
                          // M17 · UX-31: the goal goes under the figure when the
                          // two do not fit.
                          SpreadWrap(
                            spacing: 8,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text('${challenge.myProgress.toInt()} ${challenge.unit}',
                                  style: const TextStyle(color: AppColors.purple, fontSize: 22, fontWeight: FontWeight.bold)),
                              Text('Goal: ${challenge.targetValue} ${challenge.unit}',
                                  style: const TextStyle(color: AppColors.textSecondary, fontSize: 13)),
                            ],
                          ),
                          const SizedBox(height: 12),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: LinearProgressIndicator(
                              value: challenge.progressPercent,
                              backgroundColor: AppColors.surfaceDarkElevated,
                              valueColor: const AlwaysStoppedAnimation<Color>(AppColors.purple),
                              minHeight: 12,
                            ),
                          ),
                        ],
                      ),
                    ).animate(delay: 300.ms).fadeIn(duration: 400.ms),
                    const SizedBox(height: 24),
                  ],
                  const Text('About', style: TextStyle(color: AppColors.white, fontSize: 16, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 8),
                  Text(challenge.description,
                      style: const TextStyle(color: AppColors.textSecondary, fontSize: 14, height: 1.6))
                      .animate(delay: 400.ms).fadeIn(duration: 400.ms),
                  const SizedBox(height: 24),
                  const Text('Rewards', style: TextStyle(color: AppColors.white, fontSize: 16, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 12),
                  ...challenge.rewards.asMap().entries.map((entry) =>
                    Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: AppColors.surfaceDark,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: AppColors.surfaceDarkElevated),
                      ),
                      // M17 · UX-31: "Rank #N" goes under the title when beside
                      // it it would need more than 30% of the row.
                      child: LayoutBuilder(builder: (context, box) {
                        const rankStyle = TextStyle(color: AppColors.textTertiary, fontSize: 11);
                        final label = 'Rank #${entry.value.requiredRank}';
                        final rank = Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            color: AppColors.surfaceDarkElevated,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(label, style: rankStyle),
                        );
                        final beside = lineWidth(context, label, rankStyle) + 20 <= box.maxWidth * 0.3;
                        return Row(
                          children: [
                            Text(entry.value.emoji, style: const TextStyle(fontSize: 24)),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(entry.value.title,
                                      style: const TextStyle(color: AppColors.white, fontSize: 14, fontWeight: FontWeight.w600)),
                                  Text(entry.value.description,
                                      style: const TextStyle(color: AppColors.textSecondary, fontSize: 12)),
                                  if (!beside) ...[
                                    const SizedBox(height: 6),
                                    rank,
                                  ],
                                ],
                              ),
                            ),
                            if (beside) rank,
                          ],
                        );
                      }),
                    ).animate(delay: Duration(milliseconds: 500 + (entry.key * 80))).fadeIn(duration: 300.ms),
                  ),
                  const SizedBox(height: 24),
                  const Text('Badges', style: TextStyle(color: AppColors.white, fontSize: 16, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 12),
                  Row(
                    children: challenge.badges.map((badge) => Expanded(
                      child: Container(
                        margin: const EdgeInsets.only(right: 8),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: AppColors.surfaceDark,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: AppColors.surfaceDarkElevated),
                        ),
                        child: Column(
                          children: [
                            Text(badge.emoji, style: const TextStyle(fontSize: 28)),
                            const SizedBox(height: 6),
                            Text(badge.name,
                                style: const TextStyle(color: AppColors.white, fontSize: 11, fontWeight: FontWeight.w600),
                                textAlign: TextAlign.center),
                            const SizedBox(height: 2),
                            Text(badge.description,
                                style: const TextStyle(color: AppColors.textTertiary, fontSize: 10),
                                textAlign: TextAlign.center),
                          ],
                        ),
                      ),
                    )).toList(),
                  ).animate(delay: 600.ms).fadeIn(duration: 400.ms),
                  if (challenge.leaderboard.isNotEmpty) ...[
                    const SizedBox(height: 24),
                    const Text('Leaderboard', style: TextStyle(color: AppColors.white, fontSize: 16, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 12),
                    ...challenge.leaderboard.asMap().entries.map((entry) =>
                      LeaderboardTile(entry: entry.value, index: entry.key)),
                  ],
                  const SizedBox(height: 24),
                  if (!challenge.isJoined && challenge.status != ChallengeStatus.completed)
                    ElevatedButton(
                      // The join's result decides, as on the challenge card:
                      // it was ignored, so a join that failed still played the
                      // success haptic and closed the screen as if it had worked.
                      onPressed: () async {
                        final joiner = ref.read(currentUserProvider)?.id;
                        final ok = await ref
                            .read(challengeNotifierProvider.notifier)
                            .joinChallenge(challenge.id);
                        if (!context.mounted) return;
                        // P0-FL-57a: the join was the member's who tapped. If
                        // another has signed in since, none of this is theirs.
                        if (ref.read(currentUserProvider)?.id != joiner) return;
                        if (ok == null) return; // M18 · MC-3: already joining
                        if (ok) {
                          AppAnimations.hapticSuccess();
                          context.pop();
                        } else {
                          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                              content: Text('Unable to join — please try again.')));
                        }
                      },
                      child: const Text('Join Challenge'),
                    ).animate(delay: 700.ms).fadeIn(duration: 400.ms),
                  const SizedBox(height: 32),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  static const _headerPad = 16.0;
  static const _emojiStyle = TextStyle(fontSize: 56);
  static const _titleStyle = TextStyle(color: AppColors.white, fontSize: 20, fontWeight: FontWeight.bold);
  static const _coachStyle = TextStyle(color: AppColors.textSecondary, fontSize: 13);

  /// The app bar's expanded height: 220 dp, or the header it holds measured
  /// at this width and text size when that is taller.
  double _headerHeight(BuildContext context, Challenge c) {
    final width = MediaQuery.sizeOf(context).width - 2 * _headerPad;
    final scaler = MediaQuery.textScalerOf(context);
    // The header sits in the Scaffold's Material, whose text style is the
    // theme's body style (its line height matters), not this context's.
    final base = Theme.of(context).textTheme.bodyMedium ??
        DefaultTextStyle.of(context).style;
    double height(String text, TextStyle style) {
      final p = TextPainter(
        text: TextSpan(text: text, style: base.merge(style)),
        textDirection: TextDirection.ltr,
        textAlign: TextAlign.center,
        textScaler: scaler,
      )..layout(maxWidth: width);
      final h = p.height;
      p.dispose();
      return h;
    }

    final content = 40 + height(c.emoji, _emojiStyle) + 8 +
        height(c.title, _titleStyle) +
        (c.coachName.isEmpty ? 0 : height('by ${c.coachName}', _coachStyle));
    return content + 24 > 220 ? content + 24 : 220;
  }

  Widget _buildStatCard(String value, String label, IconData icon) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 14),
        decoration: BoxDecoration(
          color: AppColors.surfaceDark,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.surfaceDarkElevated),
        ),
        child: Column(
          children: [
            Icon(icon, color: AppColors.purple, size: 20),
            const SizedBox(height: 6),
            Text(value, style: const TextStyle(color: AppColors.white, fontSize: 18, fontWeight: FontWeight.bold)),
            Text(label, style: const TextStyle(color: AppColors.textTertiary, fontSize: 10)),
          ],
        ),
      ),
    );
  }
}
