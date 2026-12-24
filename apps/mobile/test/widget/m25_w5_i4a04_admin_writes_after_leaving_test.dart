import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/data/admin_metrics_service.dart';
import 'package:circle_fitness/features/admin/data/admin_trust_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_metrics.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/domain/admin_trust.dart';
import 'package:circle_fitness/features/admin/presentation/admin_ecosystem_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_people_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_trust_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';
import '../support/session_switch.dart';

// M25 · I4A-04 (REVIEW_I4_ASYNC) · the admin console's six writes (Ecosystem:
// moderate, create event, edit event; Trust: resolve incident, disable the
// Guardian; People: rename) left while the write is in flight.
//
// Each refreshed its lists with `ref.invalidate(...)` AFTER awaiting the
// governed RPC, inside the write's try. An operator who went back meanwhile
// had disposed the widget, and Riverpod refuses `ref` then ("Cannot use "ref"
// after the widget was disposed"): the write WAS applied, but it was recorded
// as a refused write, and the admin lists (not autoDispose) kept their old
// rows for the rest of the session. The provider container is now taken
// before the first wait (M19 SA-7 (b)) and refreshed through it, outside the
// write's try, for the account that acted only.
//
// MOCKED: fake admin services whose writes are held; every read the screens
// make is an overridden provider that counts its runs. A base route watches
// the lists, as the admin console under these screens does. The signed-in
// fake server only gives the auth client its member.
// HOW TO SEE IT FAIL: admin_ecosystem_screen.dart, admin_trust_screen.dart
// and admin_people_screen.dart from cplus-run/mission25/impl/W5/before/.

const _uid = '00000000-0000-4000-8000-0000000a4a04';
const _other = '00000000-0000-4000-8000-0000000b4a04';

/// Holds every write until [gate] completes.
class _Writes {
  Completer<void>? gate;
  final calls = <String>[];
  Future<void> held(String call) async {
    calls.add(call);
    await gate?.future;
  }
}

class _Metrics implements AdminMetricsService {
  _Metrics(this.w);
  final _Writes w;

  @override
  Future<int> actOnReports(String targetType, String targetId, String action,
      {String? reason}) async {
    await w.held('actOnReports');
    return 1;
  }

  @override
  Future<String?> createEvent(
      {required String title,
      required DateTime eventDate,
      String? description,
      String? location,
      int? maxCapacity}) async {
    await w.held('createEvent');
    return 'new-1';
  }

  @override
  Future<void> updateEvent(
          {required String eventId,
          String? title,
          String? description,
          String? location,
          DateTime? eventDate,
          int? maxCapacity}) =>
      w.held('updateEvent');

  @override
  Future<void> updateUserName(
          {required String userId, String? firstName, String? lastName}) =>
      w.held('updateUserName');

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Trust extends AdminTrustService {
  _Trust(this.w) : super(client: null);
  final _Writes w;

  @override
  Future<void> resolveIncident(String incidentId, String resolution) =>
      w.held('resolveIncident');

  @override
  Future<void> disableGuardian(String reason) => w.held('disableGuardian');
}

/// One write: the screen it is on, what the operator does until the write
/// is out, the origin its failure is recorded under, and the lists it
/// refreshes.
class _Site {
  const _Site(this.name, this.screen, this.act, this.origin, this.refreshed);
  final String name;
  final Widget screen;
  final Future<void> Function(WidgetTester t) act;
  final String origin;
  final List<String> refreshed;
}

Future<void> _inDialog(WidgetTester t, String label) async {
  await t.tap(find.descendant(
      of: find.byType(AlertDialog), matching: find.text(label)));
  await t.pump();
}

final _sites = <_Site>[
  _Site('Ecosystem · dismiss a report', const AdminEcosystemScreen(),
      (t) async {
    await t.tap(find.text('Dismiss'));
    await t.pumpAndSettle();
    await _inDialog(t, 'Dismiss');
  }, 'admin_ecosystem.moderate', ['openReports', 'communityOverview']),
  _Site('Ecosystem · create an event', const AdminEcosystemScreen(), (t) async {
    await t.tap(find.text('Create event'));
    await t.pumpAndSettle();
    await t.enterText(
        find.widgetWithText(TextField, 'Title'), 'Spring workshop');
    await t.tap(find.text('Choose date'));
    await t.pumpAndSettle();
    await t.tap(find.text('OK'));
    await t.pumpAndSettle();
    await _inDialog(t, 'Create');
  }, 'admin_ecosystem.createEvent', ['eventsOverview', 'eventDirectory']),
  _Site('Ecosystem · edit an event', const AdminEcosystemScreen(), (t) async {
    await t.tap(find.text('Edit event'));
    await t.pumpAndSettle();
    await t.enterText(
        find.widgetWithText(TextField, 'Title'), 'Autumn workshop II');
    await _inDialog(t, 'Save');
  }, 'admin_ecosystem.updateEvent', ['eventDirectory', 'eventsOverview']),
  _Site('Trust · resolve an incident', const AdminTrustScreen(), (t) async {
    await t.tap(find.text('Resolve'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'rotated the key');
    await t.pump();
    await _inDialog(t, 'Record');
  }, 'admin_trust.resolveIncident', ['incidents']),
  _Site('Trust · disable the Guardian', const AdminTrustScreen(), (t) async {
    await t.tap(find.text('Disable Guardian…'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'runaway evaluation loop');
    await t.pump();
    await _inDialog(t, 'Disable');
  }, 'admin_trust.disableGuardian', ['guardianState']),
  _Site('People · rename', const AdminPeopleScreen(), (t) async {
    await t.tap(find.text('Edit profile'));
    await t.pumpAndSettle();
    await t.enterText(find.widgetWithText(TextField, 'First name'), 'Renamed');
    await _inDialog(t, 'Save');
  }, 'admin_people.updateUserName', ['userDirectory']),
];

void main() {
  late _Writes writes;
  final reported = <AppFailure>[];
  final reads = <String, int>{};

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  setUp(() async {
    await signInAs(_uid);
    writes = _Writes();
    reported.clear();
    reads.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// [p] answered by [value], counting its runs under [name].
  Override counted<T>(FutureProvider<T> p, String name, T Function() value) =>
      p.overrideWith((_) async {
        reads[name] = (reads[name] ?? 0) + 1;
        return value();
      });

  final nav = GlobalKey<NavigatorState>();

  Future<void> open(WidgetTester t, Widget screen) async {
    await t.binding.setSurfaceSize(const Size(500, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final watched = <ProviderListenable<Object?>>[
      adminOpenReportsProvider,
      adminCommunityOverviewProvider,
      adminEventsOverviewProvider,
      adminEventDirectoryProvider,
      adminIncidentsProvider,
      adminGuardianStateProvider,
      adminUserDirectoryProvider,
    ];
    await t.pumpWidget(ProviderScope(
      overrides: [
        adminMetricsServiceProvider.overrideWithValue(_Metrics(writes)),
        adminTrustServiceProvider.overrideWithValue(_Trust(writes)),
        // Ecosystem.
        counted(
            adminOpenReportsProvider,
            'openReports',
            () => [
                  AdminContentReport.fromRow(const {
                    'id': 'r1',
                    'target_type': 'post',
                    'target_id': 'p1',
                    'reason': 'spam',
                    'created_at': '2026-10-07T03:00:00Z',
                  }),
                ]),
        counted<AdminCommunityOverview?>(
            adminCommunityOverviewProvider, 'communityOverview', () => null),
        counted(
            adminEventsOverviewProvider,
            'eventsOverview',
            () => AdminEventsOverview.fromRow(const {
                  'events_total': 1,
                  'event_registrations_total': 0,
                  'event_registrations_attended': 0,
                  'event_attendance_rate_pct': 0,
                  'event_registrations_30d': 0,
                })),
        counted(
            adminEventDirectoryProvider,
            'eventDirectory',
            () => [
                  AdminEventRow.fromRow(const {
                    'id': 'e1',
                    'title': 'Autumn workshop',
                    'status': 'upcoming',
                    'event_date': '2027-01-09T09:00:00Z',
                    'max_capacity': 50,
                  }),
                ]),
        adminTrainingOverviewProvider.overrideWith((_) async => null),
        adminRevenueOverviewProvider.overrideWith((_) async => null),
        adminWearableConnectionsProvider.overrideWith((_) async => null),
        adminCanModerateProvider.overrideWith((_) async => true),
        adminCanCreateEventsProvider.overrideWith((_) async => true),
        adminCanUpdateEventsProvider.overrideWith((_) async => true),
        // Trust.
        counted(
            adminIncidentsProvider,
            'incidents',
            () => [
                  AdminIncident.fromRow(const {
                    'id': 'i1',
                    'summary': '38 failed sign-ins',
                    'severity': 'Critical',
                    'scope': 'Security',
                  }),
                ]),
        counted(adminGuardianStateProvider, 'guardianState',
            () => AdminGuardianState.fromRow(const {'state': 'Active'})),
        adminCanViewGuardianProvider.overrideWith((_) async => true),
        adminCanManageGuardianProvider.overrideWith((_) async => true),
        adminCanUpdateIncidentsProvider.overrideWith((_) async => true),
        adminGovernancePoliciesProvider.overrideWith((_) async => null),
        adminSecurityEventsProvider.overrideWith((_) async => null),
        adminAuditEventsProvider.overrideWith((_) async => null),
        // People.
        counted(
            adminUserDirectoryProvider,
            'userDirectory',
            () => [
                  AdminUserDirectoryEntry.fromRow(const {
                    'id': 'u1',
                    'first_name': 'Probe',
                    'last_name': 'Member',
                    'email': 'probe@qa.invalid',
                    'role': 'client',
                  }),
                ]),
        adminCanUpdateUsersProvider.overrideWith((_) async => true),
        adminUserOverviewProvider.overrideWith((_) async => null),
        adminReleaseStatusProvider.overrideWith((_) async => null),
      ],
      child: MaterialApp(
          home: Navigator(
              key: nav,
              onGenerateInitialRoutes: (_, __) => [
                    MaterialPageRoute<void>(
                        builder: (_) =>
                            Scaffold(body: Consumer(builder: (_, ref, __) {
                              for (final p in watched) {
                                ref.watch(p);
                              }
                              return const Text('ADMIN');
                            }))),
                    MaterialPageRoute<void>(builder: (_) => screen),
                  ])),
    ));
    await t.pumpAndSettle();
  }

  /// Opens [s]'s screen, makes its write with the answer held, and leaves.
  Future<Map<String, int>> writeHeldThenLeave(WidgetTester t, _Site s) async {
    await open(t, s.screen);
    writes.gate = Completer<void>();
    await s.act(t);
    await t.pumpAndSettle();
    expect(writes.calls, hasLength(1), reason: 'premise: the write is out');
    final before = Map.of(reads);
    nav.currentState!.pop();
    await t.pumpAndSettle();
    expect(find.byWidget(s.screen), findsNothing,
        reason: 'premise: the screen is gone');
    return before;
  }

  Iterable<AppFailure> writeFailures(_Site s) =>
      reported.where((f) => f.origin == s.origin).toList();

  for (final s in _sites) {
    group(s.name, () {
      testWidgets(
          'applied after the operator left: not recorded as refused, '
          'and the lists are read again', (t) async {
        final before = await writeHeldThenLeave(t, s);
        writes.gate!.complete();
        await t.pumpAndSettle();
        expect(writeFailures(s), isEmpty,
            reason: 'THE defect: an applied write was recorded as refused '
                '("Cannot use ref after the widget was disposed")');
        for (final l in s.refreshed) {
          expect(reads[l], before[l]! + 1,
              reason: 'THE defect: $l kept its rows from before the write');
        }
      });

      testWidgets(
          'another account signed in before it answered: nothing is '
          'read again for it', (t) async {
        await writeHeldThenLeave(t, s);
        await t.runAsync(() => signInAs(_other));
        await t.pumpAndSettle();
        final afterSwitch = Map.of(reads);
        writes.gate!.complete();
        await t.pumpAndSettle();
        expect(writeFailures(s), isEmpty);
        expect(reads, afterSwitch,
            reason: 'the write was the previous account\'s');
      });

      testWidgets('control: applied with the screen open, as before',
          (t) async {
        await open(t, s.screen);
        final before = Map.of(reads);
        await s.act(t);
        await t.pumpAndSettle();
        expect(writes.calls, hasLength(1), reason: 'premise');
        expect(writeFailures(s), isEmpty);
        for (final l in s.refreshed) {
          expect(reads[l], before[l]! + 1, reason: '$l is read again');
        }
      });
    });
  }
}
