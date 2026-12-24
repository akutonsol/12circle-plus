import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/data/admin_metrics_service.dart';
import 'package:circle_fitness/features/admin/data/admin_trust_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_metrics.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_ecosystem_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_people_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_trust_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 23 · P3 · H-14 (category-1 part).
//
//  1. Trust · Resolve: "Record" with an empty note did nothing at all — the
//     dialog closed and `if (text.isEmpty) return;` dropped it silently. Now
//     "Record" is disabled while the note is blank (the moderation dialog's
//     own disabled-while-invalid rule, admin_ecosystem_screen.dart), so the
//     silent no-op cannot be reached.
//  2. The dialog TextEditingControllers named in the triage
//     (admin_people_screen.dart rename; admin_ecosystem_screen.dart moderation
//     reason and Create event) were never disposed. They are now disposed
//     once the dialog itself has gone — not when showDialog returns, which is
//     the START of the exit animation, while the fields still listen.
//
// NOT IN SCOPE: success snackbars after Create / Save (new copy, category 2).
//
// Harness: the real screens, every provider they read overridden, fake
// services. MOCKED. HOW TO SEE IT FAIL: the three screens from
// cplus-run/mission23/p3_impl/AD/before/ (logs/H-14_before.wt.log).

void _noop() {}

/// True once [c] has been disposed (ChangeNotifier asserts on use after).
bool _disposed(TextEditingController c) {
  try {
    c.addListener(_noop);
    c.removeListener(_noop);
    return false;
  } on FlutterError {
    return true;
  }
}

List<TextEditingController> _dialogControllers(WidgetTester t) => [
      for (final f in t.widgetList<TextField>(find.descendant(
          of: find.byType(AlertDialog), matching: find.byType(TextField))))
        f.controller!,
    ];

TextButton _dialogButton(WidgetTester t, String label) =>
    t.widget<TextButton>(find
        .ancestor(
            of: find.descendant(
                of: find.byType(AlertDialog), matching: find.text(label)),
            matching: find.byType(TextButton))
        .first);

Future<void> _tapInDialog(WidgetTester t, String label) async {
  await t.tap(find.descendant(
      of: find.byType(AlertDialog), matching: find.text(label)));
  await t.pumpAndSettle();
}

class _Trust extends AdminTrustService {
  _Trust() : super(client: null);
  final resolved = <List<String>>[];
  @override
  Future<void> resolveIncident(String incidentId, String resolution) async =>
      resolved.add([incidentId, resolution]);
}

class _Metrics implements AdminMetricsService {
  final renames = <List<String?>>[];
  final acts = <List<Object?>>[];
  @override
  Future<void> updateUserName(
          {required String userId,
          String? firstName,
          String? lastName}) async =>
      renames.add([userId, firstName, lastName]);
  @override
  Future<int> actOnReports(String targetType, String targetId, String action,
      {String? reason}) async {
    acts.add([targetType, targetId, action, reason]);
    return 1;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

Future<void> _pump(WidgetTester t, Widget screen, List<Override> o) async {
  await t.binding.setSurfaceSize(const Size(500, 4000));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.pumpWidget(
      ProviderScope(overrides: o, child: MaterialApp(home: screen)));
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  setUp(() => setFailureSink((_) {}));
  tearDown(resetFailureSink);

  group('Trust · Resolve', () {
    late _Trust trust;
    List<Override> overrides() => [
          adminTrustServiceProvider.overrideWithValue(trust = _Trust()),
          adminGuardianStateProvider.overrideWith((_) async => null),
          adminCanViewGuardianProvider.overrideWith((_) async => false),
          adminGovernancePoliciesProvider.overrideWith((_) async => null),
          adminSecurityEventsProvider.overrideWith((_) async => null),
          adminAuditEventsProvider.overrideWith((_) async => null),
          adminCanManageGuardianProvider.overrideWith((_) async => false),
          adminCanUpdateIncidentsProvider.overrideWith((_) async => true),
          adminIncidentsProvider.overrideWith((_) async => [
                AdminIncident.fromRow(const {
                  'id': 'i1',
                  'summary': '38 failed sign-ins',
                  'severity': 'Critical',
                  'scope': 'Security',
                }),
              ]),
        ];

    testWidgets('"Record" is disabled while the note is blank', (t) async {
      await _pump(t, const AdminTrustScreen(), overrides());
      await t.tap(find.text('Resolve'));
      await t.pumpAndSettle();
      expect(_dialogButton(t, 'Record').onPressed, isNull,
          reason: 'THE defect: an empty Record closed the dialog and did '
              'nothing, silently');
      await t.enterText(find.byType(TextField), '   ');
      await t.pump();
      expect(_dialogButton(t, 'Record').onPressed, isNull,
          reason: 'blank is empty: the handler trims');
      await t.enterText(find.byType(TextField), ' rotated the key ');
      await t.pump();
      expect(_dialogButton(t, 'Record').onPressed, isNotNull);
      await t.enterText(find.byType(TextField), '');
      await t.pump();
      expect(_dialogButton(t, 'Record').onPressed, isNull,
          reason: 'follows the note as it is edited');
    });

    testWidgets('control: a written note is recorded as before', (t) async {
      await _pump(t, const AdminTrustScreen(), overrides());
      await t.tap(find.text('Resolve'));
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField), ' rotated the key ');
      await t.pump();
      await _tapInDialog(t, 'Record');
      expect(trust.resolved, [
        ['i1', 'rotated the key']
      ]);
      expect(find.text('Record a resolution'), findsNothing);
    });
  });

  group('People · Edit profile', () {
    late _Metrics metrics;
    List<Override> overrides() => [
          adminMetricsServiceProvider.overrideWithValue(metrics = _Metrics()),
          currentUserProvider.overrideWithValue(null),
          adminReleaseStatusProvider.overrideWith((_) async => null),
          adminWearableConnectionsProvider.overrideWith((_) async => null),
          adminSecurityEventsProvider.overrideWith((_) async => null),
          adminUserOverviewProvider.overrideWith((_) async => null),
          adminUserDirectoryProvider.overrideWith((_) async => [
                AdminUserDirectoryEntry.fromRow(const {
                  'id': 'u1',
                  'first_name': 'Probe',
                  'last_name': 'Member',
                  'email': 'probe@qa.invalid',
                  'role': 'client',
                }),
              ]),
          adminCanUpdateUsersProvider.overrideWith((_) async => true),
        ];

    for (final save in [false, true]) {
      testWidgets(
          'the dialog controllers are disposed once it has closed '
          '(${save ? 'Save' : 'Cancel'})', (t) async {
        await _pump(t, const AdminPeopleScreen(), overrides());
        await t.tap(find.text('Edit profile'));
        await t.pumpAndSettle();
        final cs = _dialogControllers(t);
        expect(cs, hasLength(2), reason: 'premise: first and last name');
        if (save) await t.enterText(find.byType(TextField).last, 'Renamed');
        await _tapInDialog(t, save ? 'Save' : 'Cancel');
        expect(find.byType(AlertDialog), findsNothing);
        expect(t.takeException(), isNull,
            reason: 'nothing used a controller after it was disposed');
        for (final c in cs) {
          expect(_disposed(c), isTrue,
              reason: 'THE defect: the dialog controllers leaked');
        }
        if (save) {
          expect(
              metrics.renames,
              [
                ['u1', null, 'Renamed']
              ],
              reason: 'control: the text was read before disposal');
        }
      });
    }
  });

  group('Ecosystem', () {
    late _Metrics metrics;
    List<Override> overrides() => [
          adminMetricsServiceProvider.overrideWithValue(metrics = _Metrics()),
          currentUserProvider.overrideWithValue(null),
          adminCommunityOverviewProvider.overrideWith((_) async => null),
          adminEventsOverviewProvider
              .overrideWith((_) async => AdminEventsOverview.fromRow(const {
                    'events_total': 1,
                    'event_registrations_total': 0,
                    'event_registrations_attended': 0,
                    'event_attendance_rate_pct': 0,
                    'event_registrations_30d': 0,
                  })),
          adminTrainingOverviewProvider.overrideWith((_) async => null),
          adminRevenueOverviewProvider.overrideWith((_) async => null),
          adminWearableConnectionsProvider.overrideWith((_) async => null),
          adminCanCreateEventsProvider.overrideWith((_) async => true),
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
        ];

    testWidgets(
        'Create event: its three controllers are disposed once the '
        'dialog has closed', (t) async {
      await _pump(t, const AdminEcosystemScreen(), overrides());
      await t.tap(find.text('Create event'));
      await t.pumpAndSettle();
      final cs = _dialogControllers(t);
      expect(cs, hasLength(3), reason: 'premise: title, location, capacity');
      await _tapInDialog(t, 'Cancel');
      expect(find.byType(AlertDialog), findsNothing);
      expect(t.takeException(), isNull);
      for (final c in cs) {
        expect(_disposed(c), isTrue,
            reason: 'THE defect: the dialog controllers leaked');
      }
    });

    testWidgets(
        'Hide: the reason controller is disposed once the dialog has '
        'closed, after its reason was sent', (t) async {
      await _pump(t, const AdminEcosystemScreen(), overrides());
      await t.tap(find.text('Hide'));
      await t.pumpAndSettle();
      final cs = _dialogControllers(t);
      expect(cs, hasLength(1), reason: 'premise: the reason');
      await t.enterText(find.byType(TextField).last, ' targeted abuse ');
      await t.pump();
      await _tapInDialog(t, 'Hide');
      expect(find.byType(AlertDialog), findsNothing);
      expect(t.takeException(), isNull);
      expect(
          metrics.acts,
          [
            ['post', 'p1', 'hide', 'targeted abuse']
          ],
          reason: 'control: the reason was read before disposal');
      expect(_disposed(cs.single), isTrue,
          reason: 'THE defect: the dialog controller leaked');
    });
  });
}
