import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_animate/flutter_animate.dart';
import '../../../../core/theme/app_theme.dart';
import '../../../../core/animations/app_animations.dart';
import '../../data/models/challenge_model.dart';
import '../../domain/challenge_provider.dart';
import '../../../../core/utils/count_label.dart';
import '../../../../core/widgets/chip_strip.dart';
import '../../../../core/widgets/line_width.dart';
import '../../../../core/widgets/spread_wrap.dart';
import '../../../dashboard/domain/still_reading.dart' show signedInUid, stoppedFor;

class ChallengeCard extends ConsumerWidget {
  final Challenge challenge;
  final int index;

  const ChallengeCard({super.key, required this.challenge, required this.index});

  Color get _statusColor {
    switch (challenge.status) {
      case ChallengeStatus.active: return AppColors.success;
      case ChallengeStatus.upcoming: return AppColors.warning;
      case ChallengeStatus.completed: return AppColors.textTertiary;
    }
  }

  String get _statusLabel {
    switch (challenge.status) {
      case ChallengeStatus.active: return 'Active';
      case ChallengeStatus.upcoming: return 'Starting Soon';
      case ChallengeStatus.completed: return 'Completed';
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return GestureDetector(
      onTap: () {
        ref.read(selectedChallengeProvider.notifier).state = challenge;
        context.push('/challenge-detail');
        AppAnimations.hapticLight();
      },
      child: Container(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: AppColors.surfaceDark,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: challenge.isJoined && challenge.status == ChallengeStatus.active
                ? AppColors.purple.withValues(alpha:0.3)
                : AppColors.surfaceDarkElevated,
          ),
          boxShadow: challenge.isJoined && challenge.status == ChallengeStatus.active
              ? [BoxShadow(color: AppColors.purple.withValues(alpha:0.1), blurRadius: 12, offset: const Offset(0, 4))]
              : [],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // M17 · UX-31: the status pill goes under the name when beside it
            // it would need more than 30% of the row.
            LayoutBuilder(builder: (context, box) {
              final statusStyle = TextStyle(color: _statusColor, fontSize: 11, fontWeight: FontWeight.w600);
              final pill = Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: _statusColor.withValues(alpha:0.15),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(_statusLabel, style: statusStyle),
              );
              final beside = lineWidth(context, _statusLabel, statusStyle) + 20 <= box.maxWidth * 0.3;
              return Row(
                children: [
                  // M17 · UX-52: grows with its emoji (a fixed 52 cut it off
                  // from 2x).
                  TextFitSquare(
                    base: 52,
                    padding: 8,
                    decoration: BoxDecoration(
                      color: AppColors.purple.withValues(alpha:0.2),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    text: challenge.emoji,
                    style: const TextStyle(fontSize: 26),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(challenge.title,
                            style: const TextStyle(color: AppColors.white, fontSize: 15, fontWeight: FontWeight.bold)),
                        // M18 BK-9: no empty line where no coach is named.
                        if (challenge.coachName.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(challenge.coachName,
                              style: const TextStyle(color: AppColors.textSecondary, fontSize: 12)),
                        ],
                        if (!beside) ...[
                          const SizedBox(height: 6),
                          pill,
                        ],
                      ],
                    ),
                  ),
                  if (beside) pill,
                ],
              );
            }),
            const SizedBox(height: 12),
            Text(challenge.description,
                style: const TextStyle(color: AppColors.textSecondary, fontSize: 13, height: 1.5),
                maxLines: 2, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 16),
            if (challenge.isJoined && challenge.status == ChallengeStatus.active) ...[
              // M17 · UX-31: the figures go under the label when the two do
              // not fit.
              SpreadWrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('Your Progress', style: const TextStyle(color: AppColors.textSecondary, fontSize: 12)),
                  Text(
                    '${challenge.myProgress.toInt()} / ${challenge.targetValue} ${challenge.unit}',
                    style: const TextStyle(color: AppColors.purple, fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: challenge.progressPercent,
                  backgroundColor: AppColors.surfaceDarkElevated,
                  valueColor: const AlwaysStoppedAnimation<Color>(AppColors.purple),
                  minHeight: 8,
                ),
              ),
              const SizedBox(height: 12),
            ],
            // M17 · UX-31: the facts wrap, and Join / Joined goes under them
            // when they do not fit beside it.
            SpreadWrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Wrap(
                  spacing: 16,
                  runSpacing: 4,
                  children: [
                    Row(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.people_outline, color: AppColors.textTertiary, size: 14),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(countLabel(challenge.participantCount, 'participant'),
                            style: const TextStyle(color: AppColors.textTertiary, fontSize: 12)),
                      ),
                    ]),
                    if (challenge.status == ChallengeStatus.active)
                      Row(mainAxisSize: MainAxisSize.min, children: [
                        const Icon(Icons.schedule, color: AppColors.textTertiary, size: 14),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text('${countLabel(challenge.daysLeft.clamp(0, 999), 'day')} left',
                              style: const TextStyle(color: AppColors.textTertiary, fontSize: 12)),
                        ),
                      ]),
                  ],
                ),
                if (!challenge.isJoined && challenge.status != ChallengeStatus.completed)
                  GestureDetector(
                    onTap: () async {
                      final joiner = signedInUid();
                      final ok = await ref.read(challengeNotifierProvider.notifier)
                          .joinChallenge(challenge.id);
                      if (ok == null) return; // M18 · MC-3: already joining
                      // M32 · OW-2 #10: as the detail screen's Join Challenge
                      // (P0-FL-57a): if another account has signed in since,
                      // nothing of this join is theirs to feel or read.
                      if (stoppedFor(joiner, 'ChallengeCard.join',
                          'join the challenge')) {
                        return;
                      }
                      if (ok) {
                        AppAnimations.hapticSuccess();
                      } else if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Unable to join — please try again.')));
                      }
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      decoration: BoxDecoration(
                        color: AppColors.purple,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: const Text('Join', style: TextStyle(color: AppColors.white, fontSize: 13, fontWeight: FontWeight.w600)),
                    ),
                  ),
                if (challenge.isJoined)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    decoration: BoxDecoration(
                      color: AppColors.success.withValues(alpha:0.15),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.check, color: AppColors.success, size: 14),
                        SizedBox(width: 4),
                        Flexible(
                          child: Text('Joined', style: TextStyle(color: AppColors.success, fontSize: 12, fontWeight: FontWeight.w600)),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    ).animate(delay: Duration(milliseconds: index * 100))
        .fadeIn(duration: 400.ms)
        .slideY(begin: 0.2, end: 0, duration: 400.ms, curve: Curves.easeOut);
  }
}
