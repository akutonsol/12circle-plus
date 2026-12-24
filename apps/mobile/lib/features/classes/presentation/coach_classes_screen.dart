import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/identity/account_scope.dart' show refreshForAccount;
import '../../../core/observability/app_failure.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/decimal_input.dart';
import '../../../shared/theme/app_background.dart';
import '../../dashboard/domain/still_reading.dart'
    show OwnedText, signedInUid, stillSignedIn, stoppedFor;
import '../../workout/presentation/widgets/section_load_failure.dart'
    show couldntMessage;
import '../data/models/class_model.dart';
import '../domain/class_provider.dart';
import 'create_class_screen.dart';

/// For the record only (never shown): a cancel that failed after its account
/// left — the stop and the failure, in one record (as create_class_screen).
class _FailedAfterSwitch implements Exception {
  const _FailedAfterSwitch(this.what, this.cause);
  final String what;
  final Object cause;

  @override
  String toString() =>
      '$what: the signed-in account changed; it had failed: $cause';
}

/// Coach: manage the group classes they offer — list, add, and cancel.
class CoachClassesScreen extends ConsumerWidget {
  const CoachClassesScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final classesAsync = ref.watch(myCreatedClassesProvider);
    return AppGradientBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: Colors.transparent, elevation: 0,
          iconTheme: const IconThemeData(color: AppColors.white),
          title: const Text('My Classes',
              style: TextStyle(color: AppColors.white, fontWeight: FontWeight.w700)),
        ),
        floatingActionButton: FloatingActionButton.extended(
          backgroundColor: AppColors.purple,
          icon: const Icon(Icons.add, color: Colors.white),
          label: const Text('New Class', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
          onPressed: () async {
            final created = await Navigator.push<bool>(context,
                MaterialPageRoute(builder: (_) => const CreateClassScreen()));
            if (created == true) ref.read(refreshClassesProvider.notifier).state++;
          },
        ),
        body: classesAsync.when(
          loading: () => const Center(child: CircularProgressIndicator(color: AppColors.purple)),
          error: (e, _) => Center(child: Text('Could not load classes.',
              textAlign: TextAlign.center, style: const TextStyle(color: AppColors.textSecondary))),
          data: (classes) {
            if (classes.isEmpty) {
              return const Center(child: Padding(padding: EdgeInsets.all(32),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text('🧘', style: TextStyle(fontSize: 44)),
                  SizedBox(height: 12),
                  Text('No classes yet',
                      style: TextStyle(color: AppColors.white, fontSize: 16, fontWeight: FontWeight.w700)),
                  SizedBox(height: 6),
                  Text('Tap “New Class” to offer an online group call or an in-person class.',
                      textAlign: TextAlign.center, style: TextStyle(color: AppColors.textSecondary, fontSize: 13)),
                ])));
            }
            return RefreshIndicator(
              onRefresh: () async => ref.read(refreshClassesProvider.notifier).state++,
              child: ListView.builder(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
                itemCount: classes.length,
                itemBuilder: (_, i) => _ClassRow(c: classes[i], ref: ref),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _ClassRow extends StatelessWidget {
  final FitnessClass c;
  final WidgetRef ref;
  const _ClassRow({required this.c, required this.ref});

  @override
  Widget build(BuildContext context) {
    final priceLabel = (c.price == null || c.price == 0) ? 'Free' : dollarText(c.price!);
    final when = '${c.startTime.day}/${c.startTime.month} · '
        '${c.startTime.hour.toString().padLeft(2, '0')}:${c.startTime.minute.toString().padLeft(2, '0')}';
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.surfaceDark,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.surfaceDarkElevated),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(c.isVirtual ? Icons.videocam_outlined : Icons.location_on_outlined,
              color: c.isVirtual ? const Color(0xFF60A5FA) : AppColors.purple, size: 18),
          const SizedBox(width: 8),
          Expanded(child: Text(c.title,
              style: const TextStyle(color: AppColors.white, fontSize: 15, fontWeight: FontWeight.w700))),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: priceLabel == 'Free'
                  ? AppColors.success.withValues(alpha: 0.15)
                  : AppColors.purple.withValues(alpha: 0.18),
              borderRadius: BorderRadius.circular(20)),
            child: Text(priceLabel, style: TextStyle(
                color: priceLabel == 'Free' ? AppColors.success : AppColors.purple,
                fontSize: 12, fontWeight: FontWeight.w700)),
          ),
        ]),
        const SizedBox(height: 8),
        // M17 · UX-37: the booking count goes under the time when the two do
        // not fit; each wraps beside its icon.
        Wrap(spacing: 12, runSpacing: 4, children: [
          Row(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.schedule_rounded, color: AppColors.textTertiary, size: 14),
            const SizedBox(width: 4),
            Flexible(child: Text(when, style: const TextStyle(color: AppColors.textSecondary, fontSize: 12))),
          ]),
          Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(c.isVirtual ? Icons.public : Icons.people_outline, color: AppColors.textTertiary, size: 14),
            const SizedBox(width: 4),
            Flexible(child: Text(c.isVirtual ? 'Online · unlimited' : '${c.bookedCount}/${c.capacity} booked',
                style: const TextStyle(color: AppColors.textSecondary, fontSize: 12))),
          ]),
        ]),
        const SizedBox(height: 10),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            onPressed: () => _confirmCancel(context),
            icon: const Icon(Icons.cancel_outlined, color: AppColors.error, size: 16),
            label: const Text('Cancel', style: TextStyle(color: AppColors.error, fontSize: 13)),
            style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: Size.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap),
          ),
        ),
      ]),
    );
  }

  void _confirmCancel(BuildContext context) {
    // M24 FX · AB-2: the coach the dialog opened for (as the rate-coach dialog,
    // home_screen.dart). A cancel is sent, and its outcome said, for them only.
    final owner = signedInUid();
    showDialog(
      context: context,
      builder: (dctx) => AlertDialog(
        backgroundColor: AppColors.surfaceDark,
        title: const Text('Cancel class?', style: TextStyle(color: AppColors.white, fontSize: 16)),
        content: Text('“${c.title}” will be removed from listings and any registered members freed up.',
            style: const TextStyle(color: AppColors.textSecondary)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dctx),
              child: const Text('Keep', style: TextStyle(color: AppColors.textSecondary))),
          TextButton(
            onPressed: () async {
              // M24 FX · AB-1: from the dialog's own context (the same root
              // messenger). The row's may be gone — a reload of the list while
              // the dialog is open replaces it — and the lookup threw before
              // the pop: the dialog stayed open and nothing was sent.
              final messenger = ScaffoldMessenger.of(dctx);
              // M25 · FIX5: the dialog's container (the generation's root),
              // for the refresh below.
              final container = ProviderScope.containerOf(dctx, listen: false);
              Navigator.pop(dctx);
              // AB-2: a tap after the account changed sends nothing for the next.
              if (stoppedFor(owner, 'CoachClassesScreen.cancelClass',
                  'cancel the class')) {
                return;
              }
              // M24 · B-05a: a failed cancel was an uncaught error, said to
              // nobody, and the list was refreshed as if it had worked. It is
              // recorded once and said; the list is refreshed only on success.
              // REVIEW_FX FX-1: the refresh is taken before the wait (now as
              // the container, above); it outlives the screen (not
              // autoDispose), so a success after the coach left still
              // refreshes the lists.
              try {
                await ref.read(liveClassServiceProvider).cancelClass(c.id);
              } catch (e, st) {
                // AB-2: the owner left meanwhile: one record, the stop and how
                // the cancel had failed. Nothing is said to the next account.
                if (!stillSignedIn(owner)) {
                  reportError('CoachClassesScreen.cancelClass',
                      _FailedAfterSwitch('cancel the class (answered)', e), st);
                  return;
                }
                reportError('CoachClassesScreen.cancelClass', e, st);
                if (messenger.mounted) {
                  final said = couldntMessage('cancel this session', e);
                  messenger.showSnackBar(SnackBar(
                      // Signed out when the dialog opened: nobody to own it.
                      content: owner == null
                          ? Text(said)
                          : OwnedText(said, owner: owner),
                      backgroundColor: Colors.red));
                }
                return;
              }
              if (stoppedFor(owner, 'CoachClassesScreen.cancelClass',
                  'cancel the class (answered)')) {
                return;
              }
              // AB-5: no `ref` after the await (My Classes may be gone).
              // M24 · REVIEW_I3_DE DE-1: nor may the controller be: a sign-out
              // and back in while the cancel was out disposes the scope's
              // container, and with it this controller.
              // M25 · FIX5: a disposed container is never touched; back as
              // the same coach (A -> B -> A), their NEW generation's lists are
              // refreshed, so a read it made before the cancel landed (a slow
              // cancel can land after it; `classes` has no realtime,
              // REVIEW_I3_FIKD N-3) is read again.
              refreshForAccount(container, owner,
                  (c) => c.read(refreshClassesProvider.notifier).state++);
            },
            child: const Text('Cancel class', style: TextStyle(color: AppColors.error))),
        ]),
    );
  }
}
