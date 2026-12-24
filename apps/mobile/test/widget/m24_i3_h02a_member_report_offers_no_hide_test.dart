import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/data/admin_metrics_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_metrics.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_ecosystem_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 24 · Item 3 · H-02a (the decision-free part of M21 H-02).
//
// The moderation queue offered "Hide" on every open report, a reported
// MEMBER ('user') included. Migration 234's admin_act_on_reports refuses
// every action but 'dismiss' for target_type 'user'
// (234_community_moderation_queue.sql:290-291, "a report about a member can
// only be dismissed here"; suspending an account is NEW-MOD-ACCOUNT-ACTION,
// not built). So Hide on a member's report always ended in "That action was
// not applied…". The row no longer offers an action the server always
// refuses — the screen's own pattern for an unavailable action (the actions
// are not drawn without Community · update). Dismiss is unchanged.
//
// NOT IN SCOPE: any wording saying why a member's report has no Hide (new
// copy, owner), and H-02's remainder (234 on QA; staff copy).
//
// Harness: the real screen, every provider it reads overridden, a fake
// service. MOCKED. HOW TO SEE IT FAIL: admin_ecosystem_screen.dart from
// cplus-run/mission24/impl/I3_C/before/ (logs/H-02a_before.log).

class _Metrics implements AdminMetricsService {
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

AdminContentReport _report(String id, String type, String reason) =>
    AdminContentReport.fromRow({
      'id': id,
      'target_type': type,
      'target_id': '$type-1',
      'reason': reason,
      'created_at': '2026-10-07T03:00:00Z',
    });

/// The row that shows [reason]: the nearest Row around the reporter's words.
Finder _row(String reason) =>
    find.ancestor(of: find.text(reason), matching: find.byType(Row)).first;

Finder _inRow(String reason, String label) =>
    find.descendant(of: _row(reason), matching: find.text(label));

void main() {
  late _Metrics metrics;
  setUp(() => setFailureSink((_) {}));
  tearDown(resetFailureSink);

  Future<void> pump(WidgetTester t, List<AdminContentReport> reports,
      {bool canModerate = true}) async {
    await t.binding.setSurfaceSize(const Size(500, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      overrides: [
        adminMetricsServiceProvider.overrideWithValue(metrics = _Metrics()),
        currentUserProvider.overrideWithValue(null),
        adminCommunityOverviewProvider.overrideWith((_) async => null),
        adminEventsOverviewProvider.overrideWith((_) async => null),
        adminTrainingOverviewProvider.overrideWith((_) async => null),
        adminRevenueOverviewProvider.overrideWith((_) async => null),
        adminWearableConnectionsProvider.overrideWith((_) async => null),
        adminCanCreateEventsProvider.overrideWith((_) async => false),
        adminEventDirectoryProvider.overrideWith((_) async => null),
        adminCanUpdateEventsProvider.overrideWith((_) async => false),
        adminCanModerateProvider.overrideWith((_) async => canModerate),
        adminOpenReportsProvider.overrideWith((_) async => reports),
      ],
      child: const MaterialApp(home: AdminEcosystemScreen()),
    ));
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('a reported member offers Dismiss and no Hide (234 refuses it)',
      (t) async {
    await pump(t, [_report('r1', 'user', 'impersonating a coach')]);
    expect(find.text('impersonating a coach'), findsOneWidget,
        reason: 'premise: the report is listed');
    expect(_inRow('impersonating a coach', 'Dismiss'), findsOneWidget,
        reason: 'Dismiss is the one action 234 accepts for a member');
    expect(_inRow('impersonating a coach', 'Hide'), findsNothing,
        reason: 'THE defect: Hide was offered for a member, and 234 always '
            'refuses it');
  });

  testWidgets(
      'in a mixed queue only the member row loses Hide; posts and comments '
      'keep both actions', (t) async {
    await pump(t, [
      _report('r1', 'post', 'this is harassment'),
      _report('r2', 'user', 'impersonating a coach'),
      _report('r3', 'comment', 'spam link'),
    ]);
    for (final reason in ['this is harassment', 'spam link']) {
      expect(_inRow(reason, 'Hide'), findsOneWidget,
          reason: 'control: content can be hidden ($reason)');
      expect(_inRow(reason, 'Dismiss'), findsOneWidget,
          reason: 'control ($reason)');
    }
    expect(_inRow('impersonating a coach', 'Dismiss'), findsOneWidget);
    expect(_inRow('impersonating a coach', 'Hide'), findsNothing,
        reason: 'THE defect: Hide offered for a member');
    expect(find.text('Hide'), findsNWidgets(2),
        reason: 'one Hide per content report, none for the member');
  });

  testWidgets('control: Dismiss on a member report still sends one dismiss',
      (t) async {
    await pump(t, [_report('r1', 'user', 'impersonating a coach')]);
    await t.tap(_inRow('impersonating a coach', 'Dismiss'));
    await t.pumpAndSettle();
    expect(find.text('Dismiss this report?'), findsOneWidget,
        reason: 'premise: the existing confirmation');
    await t.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.text('Dismiss')));
    await t.pumpAndSettle();
    expect(metrics.acts, [
      ['user', 'user-1', 'dismiss', null]
    ]);
  });

  testWidgets('control: without Community · update no action is drawn at all',
      (t) async {
    await pump(t, [_report('r1', 'user', 'impersonating a coach')],
        canModerate: false);
    expect(find.text('impersonating a coach'), findsOneWidget,
        reason: 'premise: the report is listed');
    expect(find.text('Hide'), findsNothing);
    expect(find.text('Dismiss'), findsNothing);
  });
}
