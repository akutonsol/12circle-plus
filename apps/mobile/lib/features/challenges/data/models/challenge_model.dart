import '../../../../core/time/local_day.dart';

enum ChallengeType { steps, workout, nutrition, habit, custom }
enum ChallengeStatus { upcoming, active, completed }
enum BadgeType { bronze, silver, gold, platinum }

class ChallengeBadge {
  final String id;
  final String name;
  final String emoji;
  final BadgeType type;
  final String description;

  ChallengeBadge({
    required this.id,
    required this.name,
    required this.emoji,
    required this.type,
    required this.description,
  });
}

class LeaderboardEntry {
  final String userId;
  final String userName;
  final int rank;
  final double progress;
  final int score;
  final bool isMe;

  LeaderboardEntry({
    required this.userId,
    required this.userName,
    required this.rank,
    required this.progress,
    required this.score,
    required this.isMe,
  });
}

class ChallengeReward {
  final String title;
  final String description;
  final String emoji;
  final int requiredRank;

  ChallengeReward({
    required this.title,
    required this.description,
    required this.emoji,
    required this.requiredRank,
  });
}

class Challenge {
  final String id;
  final String title;
  final String description;
  final ChallengeType type;
  final ChallengeStatus status;
  final DateTime startDate;
  final DateTime endDate;
  final int targetValue;
  final String unit;
  final double myProgress;
  final int participantCount;
  final List<LeaderboardEntry> leaderboard;
  final List<ChallengeReward> rewards;
  final List<ChallengeBadge> badges;
  final bool isJoined;
  final String coachName;
  final String emoji;

  Challenge({
    required this.id,
    required this.title,
    required this.description,
    required this.type,
    required this.status,
    required this.startDate,
    required this.endDate,
    required this.targetValue,
    required this.unit,
    required this.myProgress,
    required this.participantCount,
    required this.leaderboard,
    required this.rewards,
    required this.badges,
    required this.isJoined,
    required this.coachName,
    required this.emoji,
  });

  /// Calendar days from the member's local today to the end day, not counting
  /// today: the end day itself reads 0 (as before), and after it negative.
  ///
  /// M23 · F-10: this was `endDate.difference(DateTime.now()).inDays`, hours
  /// over 24 from now to the end day's midnight — so at 10:00 on Dec 9 a
  /// challenge ending Dec 10 read 0, and a 23-hour (spring-forward) day lost
  /// one more. The days are read as BK-3's `challengeStatusOn` reads them, and
  /// subtracted as UTC dates so a DST change cannot move the count.
  int get daysLeft {
    final end = localDayOf(endDate.toLocal());
    final today = localDayOf(localNow());
    return DateTime.utc(end.year, end.month, end.day)
        .difference(DateTime.utc(today.year, today.month, today.day))
        .inDays;
  }
  /// M24 · F-06a: no target (0, or below) is 0, as Activity's challenge rows
  /// read it: `myProgress / 0` is NaN or Infinity, which `clamp` made 1.0, so
  /// a member who had done nothing read 100% and a full bar.
  double get progressPercent =>
      targetValue > 0 ? (myProgress / targetValue).clamp(0.0, 1.0) : 0.0;
}
