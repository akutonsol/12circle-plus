import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/identity/account_scope.dart' show refreshForAccount;
import '../../../core/observability/app_failure.dart';
import '../../dashboard/domain/still_reading.dart' show signedInUid;
import '../domain/entitlements.dart';
import '../domain/payment_provider.dart';
import 'upgrade_screen.dart' show ownedClientPlanProvider;
import '../../coach/domain/coach_provider.dart';

const _bg    = Color(0xFF030303);
const _brand = Color(0xFFA855F7);
const _mint  = Color(0xFF6FFBBE);
const _white = Colors.white;
const _muted = Color(0xFFCFC2D6);


/// Landing page Stripe Checkout returns to. On success we refresh entitlements
/// (the webhook has usually written the row by now) and send the user home.
class PaymentResultScreen extends ConsumerStatefulWidget {
  final bool success;
  const PaymentResultScreen({super.key, required this.success});
  @override
  ConsumerState<PaymentResultScreen> createState() => _PaymentResultScreenState();
}

/// When, after the screen opens, a successful checkout re-reads the plan
/// (Mission 32 · CN-2 (b)). Technical, not product: the first stays where the
/// single re-read was (2 s: a webhook has usually written the row by then);
/// 6 s covers a slow delivery or a cold Edge Function; 15 s one more try.
/// Three reads in all; after them the resume re-read (PlanResumeRefresh) and
/// the plan screens' own refresh take over.
const paymentRereadSchedule = [
  Duration(seconds: 2),
  Duration(seconds: 6),
  Duration(seconds: 15),
];

class _PaymentResultScreenState extends ConsumerState<PaymentResultScreen> {
  /// The account the checkout was for, and its generation's container: the
  /// re-reads are theirs only.
  String? _owner;
  ProviderContainer? _mine;

  /// This account's plan from before the purchase, when known; else the first
  /// re-read's answer. A re-read that answers anything else ends the schedule.
  ClientPlan? _before;
  int _step = 0;
  Timer? _next;
  bool _stopped = false;

  @override
  void initState() {
    super.initState();
    if (widget.success) {
      _owner = signedInUid();
      _mine = ProviderScope.containerOf(context, listen: false);
      // This account's only (P0-FL-60a): never a plan held over from another.
      _before = ref.read(ownedClientPlanProvider).value;
      _schedule();
    }
  }

  @override
  void dispose() {
    _stopped = true;
    _next?.cancel();
    super.dispose();
  }

  void _schedule() {
    if (_stopped || _step >= paymentRereadSchedule.length) return;
    final at = paymentRereadSchedule[_step];
    final gap = _step == 0 ? at : at - paymentRereadSchedule[_step - 1];
    _next = Timer(gap, _reread);
  }

  /// Refreshes plan + subscriptions on the checkout account's container, then
  /// waits for the plan. Stops when the screen has left, when that account is
  /// no longer signed in or this tree is no longer its generation's
  /// ([refreshForAccount]), at the budget, or once the plan has changed.
  Future<void> _reread() async {
    _step++;
    final mine = _mine;
    ProviderContainer? live;
    if (!_stopped && mine != null) {
      refreshForAccount(mine, _owner, (c) {
        if (!identical(c, mine)) return; // another generation reads its own
        c.invalidate(clientPlanProvider);
        c.invalidate(membershipTierProvider);
        c.invalidate(coachPlanTierProvider);
        c.invalidate(mySubscriptionsProvider);
        c.invalidate(assignedCoachProvider);
        live = c;
      });
    }
    final container = live;
    if (container == null) {
      _stopped = true;
      return;
    }
    ClientPlan? now;
    try {
      now = await container.read(clientPlanProvider.future);
    } catch (e, st) {
      // Shown where the plan is used (a paywall's retry); here it is only
      // tried again at the next step.
      reportError('PaymentResultScreen.reread', e, st);
    }
    if (_stopped || !mounted) return;
    if (now != null) {
      final before = _before;
      if (before == null) {
        _before = now;
      } else if (now != before) {
        _stopped = true;
        return;
      }
    }
    _schedule();
  }

  @override
  Widget build(BuildContext context) {
    final ok = widget.success;
    final accent = ok ? _mint : _muted;
    // If this purchase connected them to a coach, send them to book sessions.
    // This account's coach only (P0-FL-60a, A-21), through the one shared
    // owner-tagged read (R-RM1-04), so a failure is recorded once.
    final hasCoach = ref.watch(ownedAssignedCoachProvider).value != null;
    return Scaffold(
      backgroundColor: _bg,
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 84,
                height: 84,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.15),
                  shape: BoxShape.circle,
                  boxShadow: [BoxShadow(color: accent.withValues(alpha: 0.3), blurRadius: 24)],
                ),
                child: Icon(
                    ok ? Icons.check_rounded : Icons.close_rounded,
                    color: accent, size: 44),
              ),
              const SizedBox(height: 24),
              Text(ok ? 'You’re all set!' : 'Checkout canceled',
                  style: const TextStyle(
                      color: _white, fontSize: 24, fontWeight: FontWeight.w800)),
              const SizedBox(height: 8),
              Text(
                ok
                    // Neutral on purpose (integration review 5, F1): since migration 208 a
                    // delayed payment method grants nothing until the payment clears, so
                    // the return from Checkout is not proof that access has started.
                    ? 'Payment received. Your access starts as soon as your payment clears — usually right away.'
                    : 'No charge was made. You can upgrade any time.',
                textAlign: TextAlign.center,
                style: const TextStyle(color: _muted, fontSize: 14, height: 1.4),
              ),
              const SizedBox(height: 28),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: _brand,
                    foregroundColor: _white,
                    padding: const EdgeInsets.symmetric(vertical: 15),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14)),
                  ),
                  onPressed: () => context.go(ok
                      ? (hasCoach ? '/booking-handoff' : '/subscription')
                      : '/upgrade'),
                  child: Text(ok ? (hasCoach ? 'Book your sessions' : 'Continue') : 'Back to plans',
                      style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15)),
                ),
              ),
              TextButton(
                onPressed: () => context.go('/directory'),
                child: const Text('Go to app', style: TextStyle(color: _muted)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
