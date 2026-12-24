import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/payments/data/payment_service.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:circle_fitness/features/payments/presentation/manage_subscription_screen.dart';
import 'package:circle_fitness/features/payments/presentation/upgrade_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 18 · MC-5 (completeness sweep): "Switch to Free" could be confirmed
// twice, and both rounds of cancellations were sent.
//
//   * Manage Subscription: Cancel stayed live while the cancellations were on
//     the wire; a second Cancel → Switch to Free sent every
//     `cancel-subscription` call again and said the outcome twice. The same
//     screen's Stop is not live until its end has answered (J12, `_stopping`,
//     keyed by account); Cancel now follows it.
//   * Upgrade: the Free card went busy only after the subscriptions read and
//     the confirmation, so a second tap during the read opened a second
//     "Switch to Free?". It is busy from the tap, as the paid path is.
//
// Harness: the real screens over the shared signed-in fake; the Stripe call is
// recorded and held, as in stop_coach_reads_subscriptions_test.dart. MOCKED.
// HOW TO SEE IT FAIL: manage_subscription_screen.dart and upgrade_screen.dart
// from cplus-run/mission18/before_copies/mc5/ (failfirst/m18_mc5_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000018c5';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/subscriptions')) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode([
            {
              'id': 'sub-m',
              'user_id': _uid,
              'kind': 'self_guided',
              'status': 'active',
              'coach_id': null,
            }
          ]))),
          200,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

class _Payments extends PaymentService {
  final cancelled = <String>[];
  Completer<void>? hold;

  @override
  Future<bool> cancelSubscription(String subscriptionRowId) async {
    cancelled.add(subscriptionRowId);
    if (hold != null) await hold!.future;
    return true;
  }
}

final _server = _Server();

Future<void> _pump(WidgetTester t, [int n = 10]) async {
  for (var i = 0; i < n; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(_server);
  });

  setUp(() {
    _server.reset();
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  void phone(WidgetTester t) {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
  }

  testWidgets(
      'Manage Subscription: Cancel is not live while Switch to Free is '
      'cancelling', (t) async {
    phone(t);
    final payments = _Payments()..hold = Completer<void>();
    await t.pumpWidget(ProviderScope(
      overrides: [
        paymentServiceProvider.overrideWithValue(payments),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        myCoachesProvider.overrideWith((ref) async => const []),
      ],
      child: const MaterialApp(home: ManageSubscriptionScreen()),
    ));
    await _pump(t);
    await t.tap(find.text('Cancel'));
    await _pump(t);
    await t.tap(find.text('Switch to Free'));
    await _pump(t);
    expect(payments.cancelled, ['sub-m'], reason: 'premise: cancelling');
    await t.tap(find.text('Cancel'), warnIfMissed: false);
    await _pump(t);
    expect(find.text('Switch to Free?'), findsNothing,
        reason: 'THE defect: a second confirmation opened while the first '
            'was cancelling');
    payments.hold!.complete();
    await _pump(t);
    expect(payments.cancelled, ['sub-m'], reason: 'one round, once');
    expect(find.text('Switched to the Free plan.'), findsOneWidget);
  });

  testWidgets(
      'Upgrade: a second tap on the Free card while it reads the '
      'subscriptions opens no second confirmation', (t) async {
    phone(t);
    final payments = _Payments();
    final subs = Completer<List<Map<String, dynamic>>>();
    await t.pumpWidget(ProviderScope(
      overrides: [
        paymentServiceProvider.overrideWithValue(payments),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        mySubscriptionsProvider.overrideWith((ref) => subs.future),
        membershipTierProvider.overrideWith((ref) async => 'self_guided'),
        assignedCoachProvider.overrideWith((ref) async => null),
      ],
      child: const MaterialApp(home: UpgradeScreen()),
    ));
    await _pump(t);
    // The card's button, by where it is (kept from a first draft that drew a
    // spinner while busy; the card now draws the same — review_post PT-8).
    final cta = t.getCenter(find.text('Switch to Free'));
    await t.tapAt(cta);
    await _pump(t, 2);
    await t.tapAt(cta);
    await _pump(t, 2);
    subs.complete(const [
      {'id': 'sub-m', 'kind': 'self_guided', 'status': 'active'},
    ]);
    await _pump(t);
    expect(find.text('Switch to Free?'), findsOneWidget,
        reason: 'THE defect: each tap during the read opened its own '
            'confirmation');
  });

  // review_post PT-8: the guard is released when the confirmation is
  // dismissed; a card that stayed "acting" would ignore every later tap.
  testWidgets('control: Upgrade, after "Keep plan" the card asks again',
      (t) async {
    phone(t);
    final payments = _Payments();
    await t.pumpWidget(ProviderScope(
      overrides: [
        paymentServiceProvider.overrideWithValue(payments),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        mySubscriptionsProvider.overrideWith((ref) async => const [
              {'id': 'sub-m', 'kind': 'self_guided', 'status': 'active'},
            ]),
        membershipTierProvider.overrideWith((ref) async => 'self_guided'),
        assignedCoachProvider.overrideWith((ref) async => null),
      ],
      child: const MaterialApp(home: UpgradeScreen()),
    ));
    await _pump(t);
    await t.tap(find.text('Switch to Free'));
    await _pump(t);
    expect(find.text('Switch to Free?'), findsOneWidget, reason: 'premise');
    await t.tap(find.text('Keep plan'));
    await _pump(t);
    expect(find.text('Switch to Free?'), findsNothing, reason: 'premise');
    await t.tap(find.text('Switch to Free'));
    await _pump(t);
    expect(find.text('Switch to Free?'), findsOneWidget,
        reason: 'the card answers again once the first tap is done');
    expect(payments.cancelled, isEmpty);
  });

  testWidgets('control: Upgrade, one tap still asks and cancels', (t) async {
    phone(t);
    final payments = _Payments();
    await t.pumpWidget(ProviderScope(
      overrides: [
        paymentServiceProvider.overrideWithValue(payments),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        mySubscriptionsProvider.overrideWith((ref) async => const [
              {'id': 'sub-m', 'kind': 'self_guided', 'status': 'active'},
            ]),
        membershipTierProvider.overrideWith((ref) async => 'self_guided'),
        assignedCoachProvider.overrideWith((ref) async => null),
      ],
      child: const MaterialApp(home: UpgradeScreen()),
    ));
    await _pump(t);
    await t.tap(find.text('Switch to Free'));
    await _pump(t);
    expect(find.text('Switch to Free?'), findsOneWidget);
    await t.tap(find.text('Switch to Free').last);
    await _pump(t);
    expect(payments.cancelled, ['sub-m']);
    expect(find.text('Switched to the Free plan.'), findsOneWidget);
  });
}
