import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/data/admin_metrics_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_metrics.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_ecosystem_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_people_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 24 · Item 3 · M23-AD-F4 (test only, from the M23 fix review
// FIX_REVIEW_P3_AD.md, finding F4).
//
// M23 · H-14 disposes each admin dialog's TextEditingControllers through
// AdminDialogControllers "once the dialog itself has gone — not when
// showDialog returns, which is the START of the exit animation, while the
// fields still listen". The M23 test (m23_p3_h14_admin_dialog_controllers_
// disposed_test.dart) only looks after pumpAndSettle, so it proves the
// controllers are disposed EVENTUALLY; a version that disposes them too
// early — when showDialog returns, or as soon as the exit animation starts —
// passes it too. Here each M23 dialog is checked one frame after it was
// closed, while it is still on screen animating out: its controllers must
// still be live, and disposed only once it has gone.
//
// Not fail-first: this pins existing, correct behaviour. Its strength is
// shown by mutants (cplus-run/mission24/impl/I3_C/notes.md, M23-AD-F4).
//
// Harness: the M23 test's (real screens, providers overridden, fake
// services). MOCKED.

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

/// Closes the dialog with [label]; then, frame by frame through its exit
/// animation, its controllers stay live; once it has gone, they are disposed.
Future<void> _closeAndCheck(
    WidgetTester t, String label, List<TextEditingController> cs) async {
  await t.tap(_inDialog(label));
  await t.pump();
  expect(find.byType(AlertDialog), findsOneWidget,
      reason: 'premise: one frame after closing, the dialog is animating out');
  var frames = 0;
  while (find.byType(AlertDialog).evaluate().isNotEmpty) {
    for (final c in cs) {
      expect(_disposed(c), isFalse,
          reason: 'disposed too early (frame $frames of the exit): the '
              'field is still on screen and listening');
    }
    expect(frames, lessThan(60), reason: 'premise: the dialog does leave');
    await t.pump(const Duration(milliseconds: 16));
    frames++;
  }
  expect(frames, greaterThan(1), reason: 'premise: an exit animation ran');
  await t.pumpAndSettle();
  expect(t.takeException(), isNull,
      reason: 'nothing used a controller after it was disposed');
  for (final c in cs) {
    expect(_disposed(c), isTrue,
        reason: 'and once the dialog has gone they are disposed (M23 · H-14)');
  }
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
          'not disposed while the dialog animates out '
          '(${save ? 'Save' : 'Cancel'})', (t) async {
        await _pump(t, const AdminPeopleScreen(), overrides());
        await t.tap(find.text('Edit profile'));
        await t.pumpAndSettle();
        final cs = _dialogControllers(t);
        expect(cs, hasLength(2), reason: 'premise: first and last name');
        if (save) await t.enterText(find.byType(TextField).last, 'Renamed');
        await _closeAndCheck(t, save ? 'Save' : 'Cancel', cs);
        expect(
            metrics.renames,
            save
                ? [
                    ['u1', null, 'Renamed']
                  ]
                : isEmpty,
            reason: 'control: the text was read when showDialog returned');
      });
    }
  });

  group('Ecosystem', () {
    late _Metrics metrics;
    List<Override> overrides() => [
          adminMetricsServiceProvider.overrideWithValue(metrics = _Metrics()),
          currentUserProvider.overrideWithValue(null),
          adminCommunityOverviewProvider.overrideWith((_) async => null),
          // "Create event" is drawn in the Events card, with its figures.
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

    testWidgets('Create event: not disposed while the dialog animates out',
        (t) async {
      await _pump(t, const AdminEcosystemScreen(), overrides());
      await t.tap(find.text('Create event'));
      await t.pumpAndSettle();
      final cs = _dialogControllers(t);
      expect(cs, hasLength(3), reason: 'premise: title, location, capacity');
      await _closeAndCheck(t, 'Cancel', cs);
    });

    for (final hide in [false, true]) {
      testWidgets(
          'Hide: the reason is not disposed while the dialog animates out '
          '(${hide ? 'Hide' : 'Cancel'})', (t) async {
        await _pump(t, const AdminEcosystemScreen(), overrides());
        await t.tap(find.text('Hide'));
        await t.pumpAndSettle();
        final cs = _dialogControllers(t);
        expect(cs, hasLength(1), reason: 'premise: the reason');
        await t.enterText(find.byType(TextField).last, ' targeted abuse ');
        await t.pump();
        await _closeAndCheck(t, hide ? 'Hide' : 'Cancel', cs);
        expect(
            metrics.acts,
            hide
                ? [
                    ['post', 'p1', 'hide', 'targeted abuse']
                  ]
                : isEmpty,
            reason: 'control: the reason was read when showDialog returned');
      });
    }
  });
}
