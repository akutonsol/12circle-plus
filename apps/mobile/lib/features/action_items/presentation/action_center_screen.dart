import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/theme/app_theme.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;
import '../../../core/identity/account_scope.dart' show refreshForAccount;
import '../../../core/observability/app_failure.dart';
import '../../../shared/theme/app_background.dart';
import '../../auth/domain/auth_provider.dart';
import '../../nutrition/domain/nutrition_provider.dart' show ownRead;
import '../../workout/presentation/widgets/section_load_failure.dart'
    show SectionLoadFailure, couldntMessage;
import '../data/models/action_item.dart';
import '../domain/action_item_provider.dart';
import '../../../core/widgets/back_leading.dart';
import '../../../core/widgets/line_width.dart';

/// Client-facing "Action Center" — the tasks the coach (or AI) assigned.
class ActionCenterScreen extends ConsumerWidget {
  const ActionCenterScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // The rows are redrawn for whoever is signed in, whatever the read is doing.
    ref.watch(currentUserProvider.select((u) => u?.id));
    final own = ownRead(ref.watch(myActionItemsProvider));
    // Theirs is kept through a refresh that fails, and that is said.
    ref.listen(myActionItemsProvider, (_, next) {
      final now = ownRead(next);
      final e = now.error;
      if (e == null || now.value == null || now.busy || !context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(couldntMessage('refresh your action items', e))));
    });
    return AppGradientBackground(
      child: Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: backLeading(context),
        title: const Text('Action Items',
            style: TextStyle(color: AppColors.white, fontWeight: FontWeight.bold)),
        iconTheme: const IconThemeData(color: AppColors.white),
      ),
      body: switch (own.value) {
        null when own.error == null => const Center(
            child: CircularProgressIndicator(color: AppColors.purple)),
        // P0-FL-63d · a failed first load says so, with a Try again that
        // reads again and shows it is busy (the error is kept while the
        // re-read is in flight, so the card stays up, `busy`). It scrolls:
        // at large text on a short phone the card is taller than the screen,
        // and Try again must stay reachable (r2, UX should-fix 1).
        null => Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: SectionLoadFailure(
                what: 'your action items',
                error: own.error,
                busy: own.busy,
                onRetry: () => ref.invalidate(myActionItemsProvider),
              ),
            )),
        final items => Builder(builder: (_) {
          if (items.isEmpty) return const _EmptyState();
          final pending = items.where((i) => !i.isCompleted).toList();
          final completed = items.where((i) => i.isCompleted).toList();
          final overdue = pending.where((i) => i.isOverdue).toList();
          final active = pending.where((i) => !i.isOverdue).toList();
          final rate = items.isEmpty ? 0.0 : completed.length / items.length;

          return RefreshIndicator(
            color: AppColors.purple,
            onRefresh: () async => ref.invalidate(myActionItemsProvider),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
              children: [
                _ProgressHeader(
                    completed: completed.length, total: items.length, rate: rate),
                if (overdue.isNotEmpty) ...[
                  const _SectionLabel('⚠️  Overdue', AppColors.error),
                  ...overdue.map((i) => _ActionTile(key: ValueKey(i.id), item: i)),
                ],
                if (active.isNotEmpty) ...[
                  const _SectionLabel('To Do', AppColors.purple),
                  ...active.map((i) => _ActionTile(key: ValueKey(i.id), item: i)),
                ],
                if (completed.isNotEmpty) ...[
                  const _SectionLabel('Completed', AppColors.success),
                  ...completed.map((i) => _ActionTile(key: ValueKey(i.id), item: i)),
                ],
              ],
            ),
          );
        }),
      },
    ));
  }
}

class _ProgressHeader extends StatelessWidget {
  final int completed, total;
  final double rate;
  const _ProgressHeader(
      {required this.completed, required this.total, required this.rate});

  @override
  Widget build(BuildContext context) {
    // UX-62: the indicator is drawn at its 36 dp minimum (the Stack loosens
    // the 56 dp box), so about 30 dp is inside its 6 dp stroke. At large text
    // the figure ran out of the ring: when it does not fit inside, it goes
    // under the ring, as Insights' score does (UX-27). At 1x it stays inside,
    // as before (post-review R6 F2: a 1.3x cut-off still let it overlap).
    const style = TextStyle(
        color: AppColors.white, fontSize: 13, fontWeight: FontWeight.bold);
    final label = '${(rate * 100).round()}%';
    final inside = MediaQuery.textScalerOf(context).scale(10) <= 10 ||
        lineWidth(context, label, style) <= 30;
    final figure = Text(label, style: style);
    final ring = SizedBox(
      width: 56,
      height: 56,
      child: Stack(alignment: Alignment.center, children: [
        CircularProgressIndicator(
          value: rate,
          strokeWidth: 6,
          backgroundColor: AppColors.surfaceDarkElevated,
          valueColor: const AlwaysStoppedAnimation(AppColors.purple),
        ),
        if (inside) figure,
      ]),
    );
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        gradient: LinearGradient(colors: [
          AppColors.purple.withValues(alpha: 0.25),
          AppColors.purple.withValues(alpha: 0.08)
        ]),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppColors.purple.withValues(alpha: 0.3)),
      ),
      child: Row(children: [
        if (inside)
          ring
        else
          Column(mainAxisSize: MainAxisSize.min, children: [
            ring,
            const SizedBox(height: 6),
            figure,
          ]),
        const SizedBox(width: 16),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text("Today's Progress",
                style: TextStyle(
                    color: AppColors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text('$completed of $total action items complete',
                style: const TextStyle(
                    color: AppColors.textSecondary, fontSize: 13)),
          ]),
        ),
      ]),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  final String text;
  final Color color;
  const _SectionLabel(this.text, this.color);
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 8),
        child: Text(text,
            style: TextStyle(
                color: color,
                fontSize: 12,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.5)),
      );
}

class _ActionTile extends ConsumerStatefulWidget {
  final ActionItem item;
  // review_final FL-6: keyed by item id where it is built, so a busy State
  // stays with its item when the list is re-read and reordered.
  const _ActionTile({super.key, required this.item});

  @override
  ConsumerState<_ActionTile> createState() => _ActionTileState();
}

class _ActionTileState extends ConsumerState<_ActionTile> {
  ActionItem get item => widget.item;

  /// M18 BK-7: this item's write is on the wire; a tap now sends nothing.
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surfaceDark,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
            color: item.isOverdue
                ? AppColors.error.withValues(alpha: 0.4)
                : AppColors.surfaceDarkElevated),
      ),
      child: Row(children: [
        Text(item.emoji, style: const TextStyle(fontSize: 22)),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(item.title,
                style: TextStyle(
                    color: AppColors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    decoration:
                        item.isCompleted ? TextDecoration.lineThrough : null)),
            if (item.description.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(item.description,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      color: AppColors.textSecondary, fontSize: 12)),
            ],
            const SizedBox(height: 4),
            Text(
                item.isOverdue
                    ? 'Overdue'
                    : item.dueDate != null
                        ? 'Due ${item.dueDate!.month}/${item.dueDate!.day}'
                        : '+${item.points} pts',
                style: TextStyle(
                    color: item.isOverdue
                        ? AppColors.error
                        : AppColors.textTertiary,
                    fontSize: 11)),
          ]),
        ),
        // M18 BK-7: a bare GestureDetector gave a screen reader no name, no
        // role and no checked state. Named from this screen's own words ("mark
        // that action item done" / "reopen that action item").
        Semantics(
          container: true,
          button: true,
          checked: item.isCompleted,
          label: item.isCompleted
              ? 'Reopen ${item.title}'
              : 'Mark ${item.title} done',
          onTap: () => _toggle(context, ref),
          excludeSemantics: true,
          child: GestureDetector(
          onTap: () => _toggle(context, ref),
          child: Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: item.isCompleted
                  ? AppColors.success
                  : Colors.transparent,
              border: Border.all(
                  color: item.isCompleted
                      ? AppColors.success
                      : AppColors.textTertiary,
                  width: 2),
            ),
            child: item.isCompleted
                ? const Icon(Icons.check, color: Colors.white, size: 18)
                : null,
          ),
        ),
        ),
      ]),
    );
  }

  Future<void> _toggle(BuildContext context, WidgetRef ref) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _save(context, ref);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save(BuildContext context, WidgetRef ref) async {
    final auth = Supabase.instance.client.auth;
    final svc = ref.read(actionItemServiceProvider);
    final messenger = ScaffoldMessenger.of(context);
    // The tile can be gone (the list re-read, or another member's) by the time
    // this answers; the container is not.
    final container = ProviderScope.containerOf(context, listen: false);
    // The member whose task this is. A tile still up is not anyone else's.
    final owner = item.clientId;
    if (auth.currentUser?.id != owner) {
      reportError('ActionCenter.identity',
          StateError('action item: the signed-in account changed'));
      return;
    }
    final reopening = item.isCompleted;
    String? failed;
    try {
      final saved = reopening
          ? await svc.reopen(item.id)
          : await svc.completeActionItem(item.id);
      if (!saved) {
        failed = "Couldn't ${reopening ? 'reopen that action item' : 'mark that '
            'action item done'} — it may already have changed. Pull down to "
            'refresh.';
      }
    } catch (e, st) {
      reportError('ActionCenter.toggle', e, st);
      failed = couldntMessage(
          reopening ? 'reopen that action item' : 'mark that action item done',
          e);
    }
    // Another member's by now: theirs to read, and nothing to say to them.
    if (auth.currentUser?.id != owner) return;
    // The same member signed out and in again meanwhile: this container is
    // disposed (and its messenger gone); M25 · FIX5: their generation's
    // container now is the one read again.
    refreshForAccount(
        container, owner, (c) => c.invalidate(myActionItemsProvider));
    if (failed != null && messenger.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(failed)));
    }
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();
  @override
  Widget build(BuildContext context) => Center(
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Icon(Icons.checklist_rounded,
              color: AppColors.purple.withValues(alpha: 0.4), size: 56),
          const SizedBox(height: 16),
          const Text('No action items yet',
              style: TextStyle(
                  color: AppColors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          const Text('Your coach will assign tasks here.',
              style: TextStyle(color: AppColors.textTertiary, fontSize: 13)),
        ]),
      );
}
