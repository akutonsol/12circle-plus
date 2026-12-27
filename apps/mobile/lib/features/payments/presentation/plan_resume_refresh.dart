import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/identity/account_scope.dart' show refreshForAccount;
import '../../dashboard/domain/still_reading.dart' show signedInUid;
import '../domain/entitlements.dart';

/// Mission 32 · CN-2 (a) · the plan is re-read when the app comes back to the
/// foreground.
///
/// Nothing did: a member whose plan changed while the app was in the
/// background (a checkout's webhook, a cancellation, another device) kept the
/// old paywall until a manual refresh (J13 "stale paywall"). This is the
/// client half of OD-M18-28's recommended option; the server half (a
/// notification on activation, OD-M19-17) is not decided and not here.
///
/// On [AppLifecycleState.resumed] it invalidates [clientPlanProvider] once:
/// * only while somebody is signed in — nothing for a signed-out device;
/// * only in the generation of the account signed in at that moment
///   ([refreshForAccount]): after an account change while in the background
///   (A -> B, or A -> B -> A) this tree is a retired generation's until the
///   next frame, and it reads nothing; the generation that replaces it reads
///   its own plan when it is built;
/// * at most once per [planResumeQuiet]: a system sheet, the notification
///   shade or a permission prompt can resume the app several times in a row.
///
/// The invalidation is a re-read only where the plan is in use (a paywall, a
/// plan screen); elsewhere the next read of it is fresh. It never writes.
/// Placed at the app root, inside the account's provider scope (main.dart).
class PlanResumeRefresh extends ConsumerStatefulWidget {
  const PlanResumeRefresh({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<PlanResumeRefresh> createState() => _PlanResumeRefreshState();
}

/// The shortest time between two resume re-reads. Technical, not product:
/// long enough to fold the bursts of resumes a system dialog causes (well
/// under a second each), short enough that leaving for a browser checkout and
/// coming back re-reads.
const planResumeQuiet = Duration(seconds: 10);

class _PlanResumeRefreshState extends ConsumerState<PlanResumeRefresh>
    with WidgetsBindingObserver {
  /// Running while a re-read was made less than [planResumeQuiet] ago.
  Timer? _quiet;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _quiet?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || _quiet != null || !mounted) {
      return;
    }
    final owner = signedInUid();
    if (owner == null) return;
    final mine = ProviderScope.containerOf(context, listen: false);
    var reread = false;
    refreshForAccount(mine, owner, (live) {
      // [owner]'s generation now is another tree's: that one reads its own.
      if (!identical(live, mine)) return;
      live.invalidate(clientPlanProvider);
      reread = true;
    });
    if (reread) _quiet = Timer(planResumeQuiet, () => _quiet = null);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
