import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

/// OD-33 · what a member can report (migration 220's content_reports.target_type).
enum ReportTarget { post, comment, user }

String reportTargetWire(ReportTarget t) => switch (t) {
      ReportTarget.post => 'post',
      ReportTarget.comment => 'comment',
      ReportTarget.user => 'user',
    };

/// How a report ended. [duplicate]: this member already has an OPEN report on
/// the same thing (report_community_content is idempotent while one is open).
enum ReportOutcome { created, duplicate }

/// report_community_content answers `{status: created|duplicate, report_id}`.
/// Anything else is not a report that was filed, so it throws.
ReportOutcome reportOutcomeFrom(Object? rpc) {
  final status = rpc is Map ? rpc['status'] : null;
  return switch (status) {
    'created' => ReportOutcome.created,
    'duplicate' => ReportOutcome.duplicate,
    _ => throw StateError('report: unexpected answer $rpc'),
  };
}

/// One report category the member may pick. The list is server data
/// (content_report_reasons, only ACTIVE rows are readable). CAP-1-REASON is the
/// owner's: the seeded list is a draft and inactive, so today this is empty
/// and the sheet offers free text only.
class ReportReason {
  const ReportReason(this.code, this.label);
  final String code;
  final String label;
}

/// The report text limit the server enforces (220: 1000 characters).
const reportTextLimit = 1000;

/// The thing acted on is no longer there for this member: hidden by a
/// moderator, deleted by its author, or its author blocked. The server says so
/// by refusing the write under row-level security (a comment or reaction on a
/// post the member can no longer read) or by "no such ..." (22023).
bool isNoLongerAvailable(Object error) {
  if (error is! PostgrestException) return false;
  final msg = error.message.toLowerCase();
  if (error.code == '42501' && msg.contains('readable post')) return true;
  return error.code == '22023' && msg.startsWith('no such');
}

/// Thrown by the feed when a write found its post gone; the post has already
/// been taken off the feed. The screen says so instead of "couldn't".
class ContentUnavailable implements Exception {
  const ContentUnavailable();
  @override
  String toString() => 'This post is no longer available.';
}

/// A member this account has blocked, for the Blocked members list.
class BlockedMember {
  const BlockedMember(this.id, this.name);
  final String id;
  final String name;
}
