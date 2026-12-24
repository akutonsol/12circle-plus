import 'package:circle_fitness/features/admin/data/platform_settings_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

// M26 · FIXR8 · REVIEW_LEDGER L-2. The "Marketplace Commission" slider runs
// 0 to 50 and had no `semanticFormatterCallback`, so Flutter spoke the share
// of the RANGE: a drawn 20.0% was announced as "40%", and the increase and
// decrease values were doubled too. It speaks the drawn text now.

const _uid = '00000000-0000-4000-8000-0000000a0026';

/// The slider's own semantics node: the one its render object makes, not the
/// focus/mouse wrappers' above it, whose value is empty.
SemanticsData _slider(WidgetTester t) => t
    .getSemantics(find.descendant(
        of: find.byType(Slider),
        matching: find.byWidgetPredicate(
            (w) => w.runtimeType.toString() == '_SliderRenderObjectWidget')))
    .getSemanticsData();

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

  for (final c in const [
    (0.20, '20.0%', '20.5%', '19.5%'),
    (0.155, '15.5%', '16.0%', '15.0%'),
  ]) {
    testWidgets('a drawn ${c.$2} is spoken as ${c.$2}', (t) async {
      final handle = t.ensureSemantics();
      await openEdit(t, c.$1);
      expect(find.text(c.$2), findsWidgets,
          reason: 'premise: the dialog draws the rate as read');
      final spoken = _slider(t);
      expect(spoken.value, c.$2,
          reason: 'THE defect: the share of the 0-50 range was spoken');
      expect(spoken.increasedValue, c.$3);
      expect(spoken.decreasedValue, c.$4);
      await close(t);
      handle.dispose();
    });
  }
}
