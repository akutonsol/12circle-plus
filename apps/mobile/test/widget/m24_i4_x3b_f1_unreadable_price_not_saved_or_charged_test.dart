import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/presentation/choose_package_screen.dart';
import 'package:circle_fitness/features/payments/data/payment_service.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/packages_server.dart';

// Mission 24 · Item 4 · batch X3b · F1 (REVIEW_I4_X3 F1, P2, a regression
// of X3's NUM-01): a package whose price is stored but cannot be read is
// neither free nor charged.
//
// X3 made the Choose a package cards and the button label read a price with
// finiteNumberOrNull (`?? 0`), so a package priced "NaN" (or ±Infinity, or a
// 1e400 decoded as Infinity) became selectable and read "$0/mo" and
// "Confirm & save schedule". `_save` still cast the price (`as num?`):
//  * "NaN": the schedule was SAVED (POST client_schedules), then the cast
//    threw, uncaught, and the button spun until the member left;
//  * 1e400: the cast passed (Infinity), Infinity > 0, and the button labelled
//    as the free path opened a PAID checkout.
// The same for the member's current plan, which the screen pre-selects.
//
// Now (interim; what an unreadable price means is an open owner decision):
// before anything is saved, the price is read with the display's own reader;
// a price that is stored but unreadable stops the save there. Nothing is
// saved, no checkout is asked, there is no hand-off; the failure is said in
// the screen's existing save-failure slot with its existing words
// (couldntMessage('save your schedule', …)), and recorded once
// (finiteNumberOrNull). A MISSING price is still the free hand-off, and a
// readable one still goes to checkout, read by the same reader.
//
// MOCKED: PackagesServer (test/support), extended here so a package row can
// go out raw (1e400 as its 401 digits); PaymentService faked (counts the
// checkouts it is asked for).
// HOW TO SEE IT FAIL: choose_package_screen.dart from
// cplus-run/mission24/impl/I4_X3b/before/ (= I4_X3's AFTER).

/// Stands for a numeric too large for a double: spliced into the raw body as
/// 1 followed by 400 zeros, which jsonEncode cannot write.
const _huge = '__HUGE__';
final _hugeDigits = '1${'0' * 400}';

class _Server extends PackagesServer {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final res = await super.send(request);
    if (request.method != 'GET' ||
        !request.url.path.endsWith('/rest/v1/coach_packages')) {
      return res;
    }
    final body =
        (await res.stream.bytesToString()).replaceAll('"$_huge"', _hugeDigits);
    return http.StreamedResponse(
        Stream.value(utf8.encode(body)), res.statusCode,
        request: request, headers: res.headers);
  }
}

class _Payments extends PaymentService {
  int checkouts = 0;
  @override
  Future<bool> startCheckout(
      {required String kind,
      String? coachId,
      String? eventId,
      String? packageId,
      String? tier}) async {
    checkouts++;
    return true;
  }
}

Map<String, Object?> _pkg(String id, String name, Object? price) => {
      'id': id,
      'coach_id': 'c1',
      'type': 'monthly',
      'name': name,
      'price': price,
      'sessions': 0,
      'description': '',
      'active': true,
    };

const _free = 'Confirm & save schedule';
const _saveMsg = "Couldn't save your schedule — try again in a moment. "
    'If it keeps happening, contact support.';

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  /// Records made from inside `_save` itself (the sink runs synchronously in
  /// reportError, so the caller is on the stack).
  final fromSave = <AppFailure>[];
  late _Payments payments;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initPackagesSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    fromSave.clear();
    setFailureSink((f) {
      reported.add(f);
      if (StackTrace.current
          .toString()
          .contains('_ChoosePackageScreenState._save')) {
        fromSave.add(f);
      }
    });
    payments = _Payments();
    await Supabase.instance.client.auth.recoverSession(sessionFor(userA));
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2600);
    addTearDown(t.view.reset);
    final router = GoRouter(initialLocation: '/choose', routes: [
      GoRoute(
          path: '/',
          builder: (_, __) => const Scaffold(body: Text('HOME')),
          routes: [
            GoRoute(
                path: 'choose',
                builder: (_, __) => const ChoosePackageScreen(
                    coachId: 'c1', coachName: 'Avery')),
          ]),
      GoRoute(
          path: '/booking-handoff',
          builder: (_, __) => const Scaffold(body: Text('BOOKING'))),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(overrides: [
      paymentServiceProvider.overrideWithValue(payments),
    ], child: MaterialApp.router(routerConfig: router)));
    await settle(t);
  }

  Future<void> tapLabel(WidgetTester t, String label) async {
    await t.ensureVisible(find.text(label));
    await t.tap(find.text(label), warnIfMissed: false);
    await settle(t);
  }

  List<String> scheduleWrites() => [
        for (final w in server.writes)
          if (w.contains('client_schedules')) w
      ];

  void expectStoppedBeforeSaving(WidgetTester t, String id) {
    expect(t.takeException(), isNull,
        reason: 'THE defect: the price cast threw, uncaught');
    expect(scheduleWrites(), isEmpty,
        reason: 'THE defect: the schedule was saved for a package whose '
            'price could not be read');
    expect(payments.checkouts, 0,
        reason: 'THE defect: a checkout was asked for (1e400)');
    expect(find.text('BOOKING'), findsNothing, reason: 'no free hand-off');
    expect(find.text(_saveMsg), findsOneWidget,
        reason: 'said where a failed save is said, in its words');
    expect(find.bySemanticsLabel('Saving'), findsNothing,
        reason: 'THE defect: the button spun for good');
    expect(find.text(_free), findsOneWidget, reason: 'the button is back');
    // Recorded once by the save (the display's own reads record too, as they
    // did; nothing else is recorded).
    expect(fromSave, hasLength(1));
    expect(fromSave.single.origin, 'finiteNumberOrNull');
    expect('${fromSave.single.error}', contains('coach_packages.price $id'));
    expect(reported.map((f) => f.origin).toSet(), {'finiteNumberOrNull'});
  }

  for (final (label, price) in [
    ('"NaN"', 'NaN' as Object),
    ('1e400 (decoded as Infinity)', _huge),
  ]) {
    testWidgets(
        'THE defect: a package priced $label is chosen and confirmed — '
        'nothing is saved, nothing is charged, the failure is said and '
        'recorded', (t) async {
      server.packages.add(_pkg('p-bad', 'Odd Monthly', price));
      await open(t);
      await t.tap(find.text('Odd Monthly'));
      await settle(t);
      expect(find.text(_free), findsOneWidget,
          reason: 'premise: shown as the no-price package (X3)');
      await tapLabel(t, _free);
      expectStoppedBeforeSaving(t, 'p-bad');
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets(
      'THE defect: the member\'s current plan is the "NaN" package (chosen '
      'for them) — confirming saves nothing and charges nothing', (t) async {
    server.packages.add(_pkg('p-bad', 'Odd Monthly', 'NaN'));
    server.schedules[userA] = {
      'client_id': userA,
      'package_id': 'p-bad',
      'days': ['monday', 'wednesday'],
      'session_time': '07:00',
    };
    await open(t);
    expect(find.text(_free), findsOneWidget,
        reason: 'premise: the current plan was chosen for them');
    await tapLabel(t, _free);
    expectStoppedBeforeSaving(t, 'p-bad');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
      'control: a package with NO price (null) is the free hand-off, as '
      'before; nothing recorded', (t) async {
    server.packages.add(_pkg('p-free', 'Open Monthly', null));
    await open(t);
    await t.tap(find.text('Open Monthly'));
    await settle(t);
    await tapLabel(t, _free);
    expect(scheduleWrites(), hasLength(1));
    expect(server.schedules[userA]!['package_id'], 'p-free');
    expect(find.text('BOOKING'), findsOneWidget);
    expect(payments.checkouts, 0);
    expect(find.textContaining("Couldn't"), findsNothing);
    expect(reported, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  for (final (label, price, shown) in [
    ('99', 99 as Object, r'$99'),
    ('"99" (a finite number sent as a string)', '99', r'$99'),
  ]) {
    testWidgets(
        'control: a readable price $label still goes to checkout, saved '
        'first, as before; nothing recorded', (t) async {
      server.packages.add(_pkg('p-paid', 'Paid Monthly', price));
      await open(t);
      await t.tap(find.text('Paid Monthly'));
      await settle(t);
      final pay = 'Continue to payment · $shown/mo';
      expect(find.text(pay), findsOneWidget, reason: 'premise');
      await tapLabel(t, pay);
      expect(t.takeException(), isNull,
          reason: 'the checkout read the price as the label does');
      expect(scheduleWrites(), hasLength(1));
      expect(payments.checkouts, 1);
      expect(find.text('BOOKING'), findsNothing);
      expect(find.textContaining("Couldn't"), findsNothing);
      expect(reported, isEmpty);
      await t.pumpWidget(const SizedBox());
    });
  }
}
