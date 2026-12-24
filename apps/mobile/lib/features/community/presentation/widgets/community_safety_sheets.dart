import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../../../../core/identity/account_scope.dart' show refreshForAccount;
import '../../../../core/observability/app_failure.dart';
import '../../../../core/theme/app_theme.dart';
import '../../../dashboard/domain/still_reading.dart' show stillSignedIn;
import '../../../workout/presentation/widgets/section_load_failure.dart'
    show couldntMessage;
import '../../data/models/post_model.dart';
import '../../domain/community_provider.dart';
import '../../domain/community_safety.dart';

// OD-33 / D-APP-3 · the community's "…" menus: Report, Block author, Delete own.
//
// Neutral by design. Nothing here decides a policy: what happens to deleted
// content (NEW-MOD-RETENTION), whether a blocked member is told
// (NEW-MOD-BLOCK-NOTICE) and which report categories exist (CAP-1-REASON) are
// the server's and the owner's. The copy says only what the app does.

String? get _me => Supabase.instance.client.auth.currentUser?.id;

/// What the "…" on a post offers: its author may delete it; anyone else may
/// report it, report its author, or block its author.
Future<void> showPostActions(
    BuildContext context, WidgetRef ref, CommunityPost post) async {
  final mine = post.userId == _me;
  final choice = await _menu(context, [
    if (mine)
      const _Choice('delete', Icons.delete_outline, 'Delete post', danger: true)
    else ...[
      const _Choice('report', Icons.flag_outlined, 'Report post'),
      _Choice('report_user', Icons.person_off_outlined, 'Report ${post.userName}'),
      _Choice('block', Icons.block, 'Block ${post.userName}', danger: true),
    ],
  ]);
  if (choice == null || !context.mounted) return;
  switch (choice) {
    case 'delete':
      await _deleteFlow(context, 'post',
          () => ref.read(postNotifierProvider.notifier).deletePost(post.id));
    case 'report':
      await openReportSheet(context, ref, ReportTarget.post, post.id, 'this post');
    case 'report_user':
      await openReportSheet(context, ref, ReportTarget.user, post.userId, post.userName);
    case 'block':
      await blockFlow(context, ref, post.userId, post.userName);
  }
}

/// What the "…" on a comment offers, by the same rule as a post.
Future<void> showCommentActions(BuildContext context, WidgetRef ref,
    CommunityPost post, PostComment comment) async {
  final mine = comment.userId == _me;
  final name = comment.userName.isEmpty ? 'this member' : comment.userName;
  final choice = await _menu(context, [
    if (mine)
      const _Choice('delete', Icons.delete_outline, 'Delete comment', danger: true)
    else ...[
      const _Choice('report', Icons.flag_outlined, 'Report comment'),
      _Choice('block', Icons.block, 'Block $name', danger: true),
    ],
  ]);
  if (choice == null || !context.mounted) return;
  switch (choice) {
    case 'delete':
      await _deleteFlow(context, 'comment',
          () => ref.read(postNotifierProvider.notifier).deleteComment(post.id, comment.id));
    case 'report':
      await openReportSheet(context, ref, ReportTarget.comment, comment.id, 'this comment');
    case 'block':
      await blockFlow(context, ref, comment.userId, name);
  }
}

/// What the "…" on a member (Members tab) offers. Nothing for oneself.
Future<void> showMemberActions(BuildContext context, WidgetRef ref,
    {required String memberId, required String name}) async {
  if (memberId == _me) return;
  final blocked = (ref.read(blockedMembersProvider).valueOrNull ?? const [])
      .any((b) => b.id == memberId);
  final choice = await _menu(context, [
    _Choice('report', Icons.flag_outlined, 'Report $name'),
    if (blocked)
      _Choice('unblock', Icons.undo, 'Unblock $name')
    else
      _Choice('block', Icons.block, 'Block $name', danger: true),
  ]);
  if (choice == null || !context.mounted) return;
  switch (choice) {
    case 'report':
      await openReportSheet(context, ref, ReportTarget.user, memberId, name);
    case 'block':
      await blockFlow(context, ref, memberId, name);
    case 'unblock':
      await unblockFlow(context, ref, memberId, name);
  }
}

// ── report ─────────────────────────────────────────────────────────────────

/// Opens the report sheet and says how it ended: sent, already reported, or
/// nothing (closed). A failure is said inside the sheet, which stays open.
Future<void> openReportSheet(BuildContext context, WidgetRef ref,
    ReportTarget target, String targetId, String what) async {
  final messenger = ScaffoldMessenger.of(context);
  final outcome = await showModalBottomSheet<ReportOutcome>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppColors.surfaceDark,
    shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
    builder: (_) => ReportSheet(target: target, targetId: targetId, what: what),
  );
  if (outcome == null) return;
  messenger.showSnackBar(SnackBar(
    content: Text(outcome == ReportOutcome.created
        ? 'Thanks. Your report was sent to the moderators.'
        : "You've already reported this. Your report is still open."),
  ));
}

class ReportSheet extends ConsumerStatefulWidget {
  const ReportSheet(
      {super.key, required this.target, required this.targetId, required this.what});
  final ReportTarget target;
  final String targetId;

  /// "this post", "this comment" or the member's name.
  final String what;

  @override
  ConsumerState<ReportSheet> createState() => _ReportSheetState();
}

class _ReportSheetState extends ConsumerState<ReportSheet> {
  final _text = TextEditingController();
  String? _code;
  bool _sending = false;
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _send(List<ReportReason> reasons) async {
    if (_sending) return;
    if (reasons.isNotEmpty && _code == null) {
      setState(() => _error = 'Choose a reason.');
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      final outcome = await ref.read(postNotifierProvider.notifier).report(
          widget.target, widget.targetId,
          reasonCode: _code, details: _text.text);
      if (mounted) Navigator.of(context).pop(outcome);
    } catch (e, st) {
      reportError('community.report', e, st, {'target_type': reportTargetWire(widget.target)});
      if (!mounted) return;
      setState(() {
        _sending = false;
        _error = isNoLongerAvailable(e)
            ? 'This is no longer available to report.'
            : couldntMessage('send your report', e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final reasonsAsync = ref.watch(reportReasonsProvider);
    final inset = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 16, 20, 20 + inset),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Report ${widget.what}',
                style: const TextStyle(
                    color: AppColors.white, fontSize: 18, fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            const Text('Your report goes to the community moderators.',
                style: TextStyle(color: AppColors.textSecondary, fontSize: 13)),
            const SizedBox(height: 12),
            ...reasonsAsync.when<List<Widget>>(
              loading: () => const [
                Padding(
                  padding: EdgeInsets.all(12),
                  child: Center(
                      child: CircularProgressIndicator(color: AppColors.purple)),
                ),
              ],
              // The categories could not be read: free text still works, so the
              // report is not blocked on them; the sheet says so.
              error: (e, _) => [
                Text(couldntMessage('load the report reasons', e),
                    style: const TextStyle(color: AppColors.warning, fontSize: 12)),
              ],
              data: (reasons) => [
                if (reasons.isNotEmpty)
                  RadioGroup<String>(
                    groupValue: _code,
                    onChanged: (v) {
                      if (!_sending) setState(() => _code = v);
                    },
                    child: Column(children: [
                      for (final r in reasons)
                        RadioListTile<String>(
                          value: r.code,
                          title: Text(r.label,
                              style: const TextStyle(color: AppColors.white, fontSize: 14)),
                          activeColor: AppColors.purple,
                          contentPadding: EdgeInsets.zero,
                        ),
                    ]),
                  ),
              ],
            ),
            TextField(
              key: const Key('report-details'),
              controller: _text,
              enabled: !_sending,
              maxLength: reportTextLimit,
              maxLines: 4,
              minLines: 2,
              style: const TextStyle(color: AppColors.white, fontSize: 14),
              decoration: InputDecoration(
                hintText: 'What happened? (optional)',
                hintStyle: const TextStyle(color: AppColors.textTertiary),
                filled: true,
                fillColor: AppColors.surfaceDarkElevated,
                counterStyle: const TextStyle(color: AppColors.textTertiary),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none),
              ),
            ),
            if (_error != null)
              Semantics(
                liveRegion: true,
                child: Padding(
                  padding: const EdgeInsets.only(top: 4, bottom: 8),
                  child: Text(_error!,
                      style: const TextStyle(color: AppColors.error, fontSize: 13)),
                ),
              ),
            const SizedBox(height: 8),
            ElevatedButton(
              onPressed: _sending
                  ? null
                  : () => _send(reasonsAsync.valueOrNull ?? const []),
              style: ElevatedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
              child: _sending
                  ? Semantics(
                      label: 'Sending',
                      child: const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: AppColors.white)),
                    )
                  : const Text('Send report'),
            ),
          ],
        ),
      ),
    );
  }
}

// ── block ──────────────────────────────────────────────────────────────────

/// Confirms, then blocks [memberId]: their posts and comments leave the feed.
Future<void> blockFlow(
    BuildContext context, WidgetRef ref, String memberId, String name) async {
  final messenger = ScaffoldMessenger.of(context);
  // M24 · I4A-01 (M19 SA-7 (b)): taken before the waits. [ref] goes with the
  // card or page that started this; refreshing through it after the member
  // left threw, and a block that went through was said and recorded as failed.
  final container = ProviderScope.containerOf(context, listen: false);
  final owner = _me;
  final ok = await _confirm(
    context,
    title: 'Block $name?',
    body: "You won't see their posts, comments or community notifications. "
        'Coaching and messages are not affected. '
        'You can unblock them from Blocked members.',
    action: 'Block',
  );
  if (ok != true) return;
  try {
    await ref.read(postNotifierProvider.notifier).blockAuthor(memberId);
  } catch (e, st) {
    reportError('community.block', e, st);
    // M24 · X1-R4: a failure is the member's who left, as a success is —
    // recorded, never said through their disposed messenger.
    if (!stillSignedIn(owner)) return;
    // M25 · I4A-X3-F6: A -> B -> A passes the identity check, but A's first
    // tree, and this messenger, went with the switch to B.
    if (messenger.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(couldntMessage('block $name', e))));
    }
    return;
  }
  // An account change disposes this container and its tree: the outcome is
  // the member's who left.
  if (!stillSignedIn(owner)) return;
  // M25 · FIX5 (REVIEW_W7 N8): back as the same member (A -> B -> A), their
  // generation's container now.
  refreshForAccount(
      container, owner, (c) => c.invalidate(blockedMembersProvider));
  if (messenger.mounted) {
    messenger.showSnackBar(SnackBar(content: Text('$name is blocked.')));
  }
}

Future<void> unblockFlow(
    BuildContext context, WidgetRef ref, String memberId, String name) async {
  final messenger = ScaffoldMessenger.of(context);
  // M24 · I4A-01 (M19 SA-7 (b)): taken before the wait. [ref] is the Blocked
  // members sheet's; closing the sheet mid-request made the refresh throw, so
  // an unblock that went through was said and recorded as failed, and the
  // list (kept alive) still showed the member as blocked.
  final container = ProviderScope.containerOf(context, listen: false);
  final owner = _me;
  try {
    await ref.read(postNotifierProvider.notifier).unblock(memberId);
  } catch (e, st) {
    reportError('community.unblock', e, st);
    // M24 · X1-R4: a failure is the member's who left, as a success is —
    // recorded, never said through their disposed messenger.
    if (!stillSignedIn(owner)) return;
    // M25 · I4A-X3-F6: as in blockFlow (A -> B -> A).
    if (messenger.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(couldntMessage('unblock $name', e))));
    }
    return;
  }
  // An account change disposes this container and its tree: the outcome is
  // the member's who left.
  if (!stillSignedIn(owner)) return;
  // M25 · FIX5 (REVIEW_W7 N8): back as the same member (A -> B -> A), their
  // generation's container now.
  refreshForAccount(
      container, owner, (c) => c.invalidate(blockedMembersProvider));
  if (messenger.mounted) {
    messenger.showSnackBar(SnackBar(content: Text('$name is unblocked.')));
  }
}

/// The members this account has blocked, each with Unblock.
class BlockedMembersSheet extends ConsumerWidget {
  const BlockedMembersSheet({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(blockedMembersProvider);
    // Mission 16 · COM-10: scrolls. A bottom sheet is at most part of the
    // screen; past a handful of members the list overflowed it and the
    // later ones could not be unblocked.
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('Blocked members',
              style: TextStyle(color: AppColors.white, fontSize: 18, fontWeight: FontWeight.w700)),
          const SizedBox(height: 12),
          ...async.when<List<Widget>>(
            loading: () => const [
              Center(child: CircularProgressIndicator(color: AppColors.purple)),
            ],
            error: (e, _) => [
              Text(couldntMessage('load your blocked members', e),
                  style: const TextStyle(color: AppColors.textSecondary)),
              TextButton(
                  onPressed: () => ref.invalidate(blockedMembersProvider),
                  child: const Text('Try again')),
            ],
            data: (members) => members.isEmpty
                ? const [
                    Text("You haven't blocked anyone.",
                        style: TextStyle(color: AppColors.textSecondary)),
                  ]
                : [
                    for (final m in members)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(m.name, style: const TextStyle(color: AppColors.white)),
                        trailing: TextButton(
                          onPressed: () => unblockFlow(context, ref, m.id, m.name),
                          child: Text('Unblock', semanticsLabel: 'Unblock ${m.name}'),
                        ),
                      ),
                  ],
          ),
        ],
      ),
    );
  }
}

Future<void> openBlockedMembers(BuildContext context) => showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surfaceDark,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (_) => const BlockedMembersSheet(),
    );

// ── delete own ─────────────────────────────────────────────────────────────

Future<void> _deleteFlow(
    BuildContext context, String what, Future<void> Function() delete) async {
  final messenger = ScaffoldMessenger.of(context);
  // M26 · FIXR4 · R4A-2: the outcome is its author's, as in [blockFlow].
  final owner = _me;
  final ok = await _confirm(
    context,
    title: 'Delete this $what?',
    body: 'It will be removed from the community for everyone.',
    action: 'Delete',
  );
  if (ok != true) return;
  try {
    await delete();
  } catch (e, st) {
    reportError('community.delete', e, st, {'what': what});
    if (!stillSignedIn(owner)) return;
    // A -> B -> A: the same member, but this messenger went with their tree.
    if (messenger.mounted) {
      messenger.showSnackBar(SnackBar(
          content: Text(isNoLongerAvailable(e)
              ? 'This $what is no longer available.'
              : couldntMessage('delete that $what', e))));
    }
    return;
  }
  if (!stillSignedIn(owner)) return;
  if (messenger.mounted) {
    messenger.showSnackBar(SnackBar(
        content: Text(what == 'post' ? 'Post deleted.' : 'Comment deleted.')));
  }
}

// ── shared ─────────────────────────────────────────────────────────────────

class _Choice {
  const _Choice(this.key, this.icon, this.label, {this.danger = false});
  final String key;
  final IconData icon;
  final String label;
  final bool danger;
}

Future<String?> _menu(BuildContext context, List<_Choice> choices) =>
    showModalBottomSheet<String>(
      context: context,
      backgroundColor: AppColors.surfaceDark,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      // M17 · UX-15: it scrolls — at large text on a small phone its last
      // choices (Block, Cancel) were below the sheet, out of reach.
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            for (final c in choices)
              ListTile(
                minTileHeight: 52,
                leading: Icon(c.icon, color: c.danger ? AppColors.error : AppColors.white),
                title: Text(c.label,
                    style: TextStyle(
                        color: c.danger ? AppColors.error : AppColors.white,
                        fontSize: 15)),
                onTap: () => Navigator.of(ctx).pop(c.key),
              ),
            ListTile(
              minTileHeight: 52,
              title: const Text('Cancel',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppColors.textSecondary)),
              onTap: () => Navigator.of(ctx).pop(),
            ),
          ],
        ),
        ),
      ),
    );

Future<bool?> _confirm(BuildContext context,
        {required String title, required String body, required String action}) =>
    showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surfaceDark,
        title: Text(title, style: const TextStyle(color: AppColors.white)),
        content: Text(body, style: const TextStyle(color: AppColors.textSecondary)),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel')),
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(action, style: const TextStyle(color: AppColors.error))),
        ],
      ),
    );
