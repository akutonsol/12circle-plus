import 'package:circle_fitness/features/admin/data/admin_metrics_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_metrics.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_ecosystem_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// OD-33 · the Ecosystem moderation queue's actions.
//
// THE DEFECT: Hide called admin_moderate_content with NO reason, and 170 refuses
// a hide without one ("hiding or removing content requires a reason"), so every
// Hide from the app was refused; and it was two calls (moderate, then resolve),
// so a partial failure could leave content hidden with its report still open.
// Now: Hide asks for a reason and sends ONE call, admin_act_on_reports (234).
//
// HOW TO SEE IT FAIL: put back c2bf035's admin_ecosystem_screen.dart -- there
// is no reason field, and actOnReports is never called.

/// Only the call under test; anything else the screen asked of the service would
/// throw (every read it makes is an overridden provider).
class _Fake implements AdminMetricsService {
  final acts = <List<Object?>>[];
  @override
  Future<int> actOnReports(String targetType, String targetId, String action,
      {String? reason}) async {
    acts.add([targetType, targetId, action, reason]);
    return 1;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  late _Fake svc;

  Future<void> pump(WidgetTester t) async {
    svc = _Fake();
    await t.binding.setSurfaceSize(const Size(500, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(null),
        adminMetricsServiceProvider.overrideWithValue(svc),
        adminCommunityOverviewProvider.overrideWith((_) async => null),
        adminEventsOverviewProvider.overrideWith((_) async => null),
        adminTrainingOverviewProvider.overrideWith((_) async => null),
        adminRevenueOverviewProvider.overrideWith((_) async => null),
        adminWearableConnectionsProvider.overrideWith((_) async => null),
        adminCanCreateEventsProvider.overrideWith((_) async => false),
        adminEventDirectoryProvider.overrideWith((_) async => null),
        adminCanUpdateEventsProvider.overrideWith((_) async => false),
        adminCanModerateProvider.overrideWith((_) async => true),
        adminOpenReportsProvider.overrideWith((_) async => [
              AdminContentReport.fromRow(const {
                'id': 'r1',
                'target_type': 'post',
                'target_id': 'p1',
                'reason': 'this is harassment',
                'created_at': '2026-10-07T03:00:00Z',
              }),
            ]),
      ],
      child: const MaterialApp(home: AdminEcosystemScreen()),
    ));
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  TextButton confirmButton(WidgetTester t, String label) => t.widget<TextButton>(find
      .ancestor(
          of: find.descendant(of: find.byType(AlertDialog), matching: find.text(label)),
          matching: find.byType(TextButton))
      .first);

  testWidgets('Hide cannot be confirmed without a reason, then sends ONE hide with it',
      (t) async {
    await pump(t);
    await t.tap(find.text('Hide'));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('moderation-reason')), findsOneWidget);
    expect(confirmButton(t, 'Hide').onPressed, isNull,
        reason: '170 refuses a hide without a reason; the button says so first');

    await t.enterText(find.byKey(const Key('moderation-reason')), '  targeted abuse ');
    await t.pumpAndSettle();
    expect(confirmButton(t, 'Hide').onPressed, isNotNull);
    await t.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Hide')));
    await t.pumpAndSettle();

    expect(svc.acts, [
      ['post', 'p1', 'hide', 'targeted abuse'],
    ]);
  });

  testWidgets('Dismiss needs no reason and sends one dismiss for the target', (t) async {
    await pump(t);
    await t.tap(find.text('Dismiss'));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('moderation-reason')), findsNothing);
    expect(find.textContaining('Every open report on this post'), findsOneWidget);
    await t.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Dismiss')));
    await t.pumpAndSettle();
    expect(svc.acts, [
      ['post', 'p1', 'dismiss', null],
    ]);
  });

  testWidgets('Cancel acts on nothing', (t) async {
    await pump(t);
    await t.tap(find.text('Hide'));
    await t.pumpAndSettle();
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(svc.acts, isEmpty);
  });
}
