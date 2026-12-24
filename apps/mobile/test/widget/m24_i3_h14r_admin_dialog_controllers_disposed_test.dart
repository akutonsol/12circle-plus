import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/data/admin_metrics_service.dart';
import 'package:circle_fitness/features/admin/data/admin_trust_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_metrics.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/domain/admin_trust.dart';
import 'package:circle_fitness/features/admin/presentation/admin_ecosystem_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_trust_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 24 · Item 3 · H-14r (the residual of M23 · H-14).
//
// Three admin dialogs created TextEditingControllers and never disposed
// them: Trust · "Record a resolution" (admin_trust_screen.dart _confirm),
// Trust · "Disable the AI Guardian?" (_GuardianDisableAction._confirm) and
// Ecosystem · "Edit event" (_EventRow._edit: title, location, capacity).
// Each is now wrapped in the existing AdminDialogControllers (M23 · H-14):
// the controllers are disposed once the dialog's own subtree has gone — not
// while it is still animating out — and the values are read, as before,
// as soon as showDialog returns.
//
// Each case also pins the timing: one frame after the dialog is closed it
// is still on screen (its exit animation), and its controllers are still
// live then.
//
// Harness: the real screens, every provider they read overridden, fake
// services. MOCKED. HOW TO SEE IT FAIL: admin_trust_screen.dart and
// admin_ecosystem_screen.dart from cplus-run/mission24/impl/I3_C/before/
// (logs/H-14r_before.log).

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

Finder _inDialog(String label) =>
    find.descendant(of: find.byType(AlertDialog), matching: find.text(label));

/// Closes the dialog with [label] and checks the two moments: during the
/// exit animation the controllers are live; once it has gone, disposed.
Future<void> _closeAndCheck(
    WidgetTester t, String label, List<TextEditingController> cs) async {
  await t.tap(_inDialog(label));
  await t.pump();
  expect(find.byType(AlertDialog), findsOneWidget,
      reason: 'premise: one frame after closing, the dialog is animating out');
  for (final c in cs) {
    expect(_disposed(c), isFalse,
        reason: 'disposed too early: the field still listens while the '
            'dialog animates out');
  }
  await t.pumpAndSettle();
  expect(find.byType(AlertDialog), findsNothing);
  expect(t.takeException(), isNull,
      reason: 'nothing used a controller after it was disposed');
  for (final c in cs) {
    expect(_disposed(c), isTrue,
        reason: 'THE defect: the dialog controllers leaked');
  }
}

class _Trust extends AdminTrustService {
  _Trust() : super(client: null);
  final resolved = <List<String>>[];
  final disabled = <String>[];
  @override
  Future<void> resolveIncident(String incidentId, String resolution) async =>
      resolved.add([incidentId, resolution]);
  @override
  Future<void> disableGuardian(String reason) async => disabled.add(reason);
}

class _Metrics implements AdminMetricsService {
  final updates = <Map<String, Object?>>[];
  @override
  Future<void> updateEvent({
    required String eventId,
    String? title,
    String? description,
    String? location,
    DateTime? eventDate,
    int? maxCapacity,
  }) async =>
      updates.add({
        'id': eventId,
        'title': title,
        'location': location,
        'date': eventDate,
        'cap': maxCapacity,
      });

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

  group('Trust', () {
    late _Trust trust;
    List<Override> overrides() => [
          adminTrustServiceProvider.overrideWithValue(trust = _Trust()),
          adminGuardianStateProvider.overrideWith(
              (_) async => AdminGuardianState.fromRow({'state': 'Active'})),
          adminCanViewGuardianProvider.overrideWith((_) async => true),
          adminGovernancePoliciesProvider.overrideWith((_) async => null),
          adminSecurityEventsProvider.overrideWith((_) async => null),
          adminAuditEventsProvider.overrideWith((_) async => null),
          adminCanManageGuardianProvider.overrideWith((_) async => true),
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

    for (final record in [false, true]) {
      testWidgets(
          'Record a resolution: the note controller is disposed once the '
          'dialog has gone (${record ? 'Record' : 'Cancel'})', (t) async {
        await _pump(t, const AdminTrustScreen(), overrides());
        await t.tap(find.text('Resolve'));
        await t.pumpAndSettle();
        expect(find.text('Record a resolution'), findsOneWidget,
            reason: 'premise');
        final cs = _dialogControllers(t);
        expect(cs, hasLength(1), reason: 'premise: the note');
        if (record) {
          await t.enterText(find.byType(TextField), ' rotated the key ');
          await t.pump();
        }
        await _closeAndCheck(t, record ? 'Record' : 'Cancel', cs);
        expect(
            trust.resolved,
            record
                ? [
                    ['i1', 'rotated the key']
                  ]
                : isEmpty,
            reason: 'control: the note was read before disposal');
      });
    }

    for (final disable in [false, true]) {
      testWidgets(
          'Disable the AI Guardian: the reason controller is disposed once '
          'the dialog has gone (${disable ? 'Disable' : 'Cancel'})', (t) async {
        await _pump(t, const AdminTrustScreen(), overrides());
        await t.tap(find.text('Disable Guardian…'));
        await t.pumpAndSettle();
        expect(find.text('Disable the AI Guardian?'), findsOneWidget,
            reason: 'premise');
        final cs = _dialogControllers(t);
        expect(cs, hasLength(1), reason: 'premise: the reason');
        if (disable) {
          await t.enterText(find.byType(TextField), ' credential stuffing ');
          await t.pump();
        }
        await _closeAndCheck(t, disable ? 'Disable' : 'Cancel', cs);
        expect(trust.disabled, disable ? ['credential stuffing'] : isEmpty,
            reason: 'control: the reason was read before disposal');
      });
    }
  });

  group('Ecosystem · Edit event', () {
    late _Metrics metrics;
    List<Override> overrides() => [
          adminMetricsServiceProvider.overrideWithValue(metrics = _Metrics()),
          currentUserProvider.overrideWithValue(null),
          adminCommunityOverviewProvider.overrideWith((_) async => null),
          adminEventsOverviewProvider.overrideWith((_) async => null),
          adminTrainingOverviewProvider.overrideWith((_) async => null),
          adminRevenueOverviewProvider.overrideWith((_) async => null),
          adminWearableConnectionsProvider.overrideWith((_) async => null),
          adminOpenReportsProvider.overrideWith((_) async => null),
          adminCanModerateProvider.overrideWith((_) async => false),
          adminCanCreateEventsProvider.overrideWith((_) async => false),
          adminEventDirectoryProvider.overrideWith((_) async => [
                AdminEventRow.fromRow(const {
                  'id': 'e1',
                  'title': 'Evening workshop',
                  'location': 'Studio 2',
                  'status': 'upcoming',
                  'event_date': '2026-10-07T22:30:00Z',
                  'max_capacity': 50,
                }),
              ]),
          adminCanUpdateEventsProvider.overrideWith((_) async => true),
        ];

    for (final save in [false, true]) {
      testWidgets(
          'its three controllers are disposed once the dialog has gone '
          '(${save ? 'Save' : 'Cancel'})', (t) async {
        await _pump(t, const AdminEcosystemScreen(), overrides());
        await t.tap(find.text('Edit event'));
        await t.pumpAndSettle();
        final cs = _dialogControllers(t);
        expect(cs, hasLength(3), reason: 'premise: title, location, capacity');
        expect(cs.map((c) => c.text), ['Evening workshop', 'Studio 2', '50'],
            reason: 'premise: prefilled from the row');
        if (save) {
          await t.enterText(
              find
                  .descendant(
                      of: find.byType(AlertDialog),
                      matching: find.byType(TextField))
                  .first,
              'Morning workshop');
          await t.enterText(
              find
                  .descendant(
                      of: find.byType(AlertDialog),
                      matching: find.byType(TextField))
                  .last,
              '60');
          await t.pump();
        }
        await _closeAndCheck(t, save ? 'Save' : 'Cancel', cs);
        expect(
            metrics.updates,
            save
                ? [
                    {
                      'id': 'e1',
                      'title': 'Morning workshop',
                      'location': null,
                      'date': null,
                      'cap': 60,
                    }
                  ]
                : isEmpty,
            reason: 'control: the fields were read before disposal, and '
                'only what changed is sent');
      });
    }
  });
}
