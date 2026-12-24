import 'package:circle_fitness/features/admin/data/platform_settings_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

// Mission 27 · B6 · D-27 (M26 ledger §3, REVIEW_FIXR8 N-1): the "Marketplace
// Commission" slider (0-50, 100 divisions) speaks the value Flutter snapped to
// the nearest 0.5 step, while the dialog draws the rate as read. A stored
// 0.1234 was drawn "12.3%" and spoken "12.5%". Only a rate written outside the
// app is off the step (Save writes a step or the rate it read).
//
// Spoken as drawn now, in the drawn text itself, for a rate whose step is
// inside the track; the next and previous values are the steps an increase or
// a decrease sets, as before. Left as it was (owner): a rate within a quarter
// step of either end (snapped to 0 or 50), where Flutter's next / previous
// value toward that end is that same step, so speaking the drawn rate there
// would also announce a wrong next / previous value.
//
// Harness: m26_fixr8_commission_slider_spoken_value_test.dart's.
// HOW TO SEE IT FAIL: admin_dashboard_screen.dart from
// cplus-run/mission27/implementations/B6_a11y_d10/before/
// (logs/FF_admin_before.log).

const _uid = '00000000-0000-4000-8000-0000000b6d27';

/// The slider's own semantics node (as in the FIXR8 test).
SemanticsNode _sliderNode(WidgetTester t) => t.getSemantics(find.descendant(
    of: find.byType(Slider),
    matching: find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_SliderRenderObjectWidget')));

class _Settings extends PlatformSettingsService {
  _Settings(this.rate);
  final double rate;
  @override
  Future<double> getMarketplaceCommission() => Future.value(rate);
}

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });
  setUp(() => server.reset());

  Future<void> openEdit(WidgetTester t, double rate) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2600);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        platformSettingsServiceProvider.overrideWithValue(_Settings(rate)),
        platformStatsProvider.overrideWith((ref) async => <String, dynamic>{}),
        recentUsersProvider.overrideWith((ref) async => const []),
      ],
      child: const MaterialApp(home: AdminDashboardScreen()),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    await t.tap(find.text('Edit'));
    await t.pumpAndSettle();
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  /// The dialog's big figure (the card draws a longer line).
  Finder figure(String s) =>
      find.descendant(of: find.byType(AlertDialog), matching: find.text(s));

  void expectSpoken(WidgetTester t, String value, String up, String down,
      {String? reason}) {
    final spoken = _sliderNode(t).getSemanticsData();
    expect(spoken.value, value, reason: reason);
    expect(spoken.increasedValue, up);
    expect(spoken.decreasedValue, down);
  }

  // (stored rate, drawn, the step Flutter speaks for it, next, previous)
  for (final c in const [
    (0.1234, '12.3%', '12.5%', '13.0%', '12.0%'),
    (0.1210, '12.1%', '12.0%', '12.5%', '11.5%'),
    (0.4870, '48.7%', '48.5%', '49.0%', '48.0%'),
    (0.0030, '0.3%', '0.5%', '1.0%', '0.0%'),
  ]) {
    testWidgets(
        'THE defect: a stored ${c.$1} is drawn ${c.$2} and spoken ${c.$2} '
        '(was ${c.$3}); next ${c.$4}, previous ${c.$5}', (t) async {
      final handle = t.ensureSemantics();
      await openEdit(t, c.$1);
      expect(figure(c.$2), findsOneWidget,
          reason: 'premise: the dialog draws the rate as read');
      expectSpoken(t, c.$2, c.$4, c.$5,
          reason: 'THE defect (D-27): the nearest step was spoken, not the '
              'rate drawn');
      await close(t);
      handle.dispose();
    });
  }

  testWidgets(
      'THE defect: from a stored 0.1234 an increase sets the next step, and '
      'it is drawn and spoken as said', (t) async {
    final handle = t.ensureSemantics();
    await openEdit(t, 0.1234);
    expectSpoken(t, '12.3%', '13.0%', '12.0%');
    final id = _sliderNode(t).id;
    t.semantics.increase(find.semantics.byPredicate((n) => n.id == id));
    await t.pumpAndSettle();
    expect(figure('13.0%'), findsOneWidget, reason: 'the step it said');
    expectSpoken(t, '13.0%', '13.5%', '12.5%');
    await close(t);
    handle.dispose();
  });

  // Left as it was (owner): within a quarter step of an end.
  for (final c in const [
    (0.0010, '0.1%', '0.0%', '0.5%', '0.0%'),
    (0.4990, '49.9%', '50.0%', '50.0%', '49.5%'),
  ]) {
    testWidgets(
        'control (left as it was, owner): a stored ${c.$1}, drawn ${c.$2}, '
        'is spoken as its step ${c.$3}', (t) async {
      final handle = t.ensureSemantics();
      await openEdit(t, c.$1);
      expect(figure(c.$2), findsOneWidget, reason: 'premise');
      expectSpoken(t, c.$3, c.$4, c.$5);
      await close(t);
      handle.dispose();
    });
  }

  for (final c in const [
    (0.20, '20.0%', '20.5%', '19.5%'),
    (0.0, '0.0%', '0.5%', '0.0%'),
    (0.50, '50.0%', '50.0%', '49.5%'),
  ]) {
    testWidgets('control (as before): a step, ${c.$2}, is spoken as drawn',
        (t) async {
      final handle = t.ensureSemantics();
      await openEdit(t, c.$1);
      expect(figure(c.$2), findsOneWidget, reason: 'premise');
      expectSpoken(t, c.$2, c.$3, c.$4);
      await close(t);
      handle.dispose();
    });
  }
}
