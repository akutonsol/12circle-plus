import 'package:circle_fitness/core/theme/twelve_circle_theme.dart';
import 'package:circle_fitness/features/admin/data/admin_metrics_service.dart';
import 'package:circle_fitness/features/admin/data/admin_trust_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_metrics.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/domain/admin_trust.dart';
import 'package:circle_fitness/features/admin/presentation/admin_ecosystem_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_tokens.dart';
import 'package:circle_fitness/features/admin/presentation/admin_trust_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';

// Mission 24 · batch C2 · C-8 (REVIEW_I3_C): every admin action M17-ENG5
// moved from a fixed `SizedBox(height: 44)` to a 44 px MINIMUM is still
// exactly 44 px at 1x (UX-49/UX-50: "at 1x nothing changes size"), under the
// default MaterialApp theme AND the app's own TwelveCircleTheme.theme
// (main.dart). The existing screen tests pin Resolve, Create event and Hide in
// the default theme; this adds Dismiss, Edit event and Disable Guardian…, and
// all six in the app's theme. The search box, the seventh, is pinned in
// m24_c2_c1_admin_search_box_44_at_1x_test.dart.
//
// The same populated fixtures as the M17-ENG5 fit harness
// (m24_i3_m17eng5_admin_tools_fit_test.dart): an admin with every
// capability, every area populated. MOCKED.

const _longReason = 'Repeatedly posting unsolicited supplement promotions '
    'with links in every pod thread after being asked to stop';

class _Metrics implements AdminMetricsService {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Trust extends AdminTrustService {
  _Trust() : super(client: null);
}

final _ecosystem = <Override>[
  adminMetricsServiceProvider.overrideWithValue(_Metrics()),
  currentUserProvider.overrideWithValue(null),
  adminCommunityOverviewProvider
      .overrideWith((_) async => AdminCommunityOverview.fromRow(const {
            'pods_total': 1284,
            'pods_active': 1102,
            'community_groups_total': 356,
            'posts_total': 9876543,
            'posts_visible': 9870001,
            'reports_open': 3,
          })),
  adminEventsOverviewProvider
      .overrideWith((_) async => AdminEventsOverview.fromRow(const {
            'events_total': 4567,
            'event_registrations_total': 123456,
            'event_registrations_attended': 98765,
            'event_attendance_rate_pct': 80.0,
            'event_registrations_30d': 23456,
          })),
  adminTrainingOverviewProvider
      .overrideWith((_) async => AdminTrainingOverview.fromRow(const {
            'programs_total': 12345,
            'workouts_total': 987654,
            'sessions_total': 4567890,
            'logs_total': 98765432,
          })),
  adminRevenueOverviewProvider.overrideWith((_) async => null),
  adminWearableConnectionsProvider
      .overrideWith((_) async => AdminWearableConnections.fromRows(const [
            {'provider': 'whoop', 'connected': true},
            {'provider': 'garmin', 'connected': true},
            {'provider': 'apple_health', 'connected': true},
          ])),
  adminCanModerateProvider.overrideWith((_) async => true),
  adminOpenReportsProvider.overrideWith((_) async => [
        for (final (i, type) in const ['post', 'comment', 'user'].indexed)
          AdminContentReport.fromRow({
            'id': 'r$i',
            'target_type': type,
            'target_id': '$type-$i',
            'reason': _longReason,
            'created_at': '2026-10-07T03:00:00Z',
          }),
      ]),
  adminCanCreateEventsProvider.overrideWith((_) async => true),
  adminEventDirectoryProvider.overrideWith((_) async => [
        AdminEventRow.fromRow(const {
          'id': 'e1',
          'title': 'Saturday Sunrise Strength & Mobility Intensive for '
              'Returning Members',
          'location': 'Riverside Community Centre, Main Hall (north entrance)',
          'status': 'upcoming',
          'event_date': '2026-10-07T22:30:00Z',
          'max_capacity': 1500,
          'current_registered': 1234,
        }),
      ]),
  adminCanUpdateEventsProvider.overrideWith((_) async => true),
];

final _trust = <Override>[
  adminTrustServiceProvider.overrideWithValue(_Trust()),
  adminGuardianStateProvider
      .overrideWith((_) async => AdminGuardianState.fromRow(const {
            'state': 'Active',
            'set_at': '2026-10-07T03:00:00Z',
          })),
  adminCanViewGuardianProvider.overrideWith((_) async => true),
  adminCanManageGuardianProvider.overrideWith((_) async => true),
  adminGovernancePoliciesProvider.overrideWith((_) async => [
        AdminGovernancePolicy.fromRow(const {
          'id': 'p1',
          'code': 'RB-01',
          'name': 'Autonomous recommendations require a human review before '
              'reaching a member',
          'category': 'Recommendation boundaries',
          'scope': 'Coaching',
          'status': 'active',
        }),
      ]),
  adminSecurityEventsProvider.overrideWith((_) async => [
        AdminAuditEvent.fromRow(const {
          'id': 's1',
          'actor_id': '00000000-0000-0000-0000-00000000aaaa',
          'subject_pseudonym': 'a1b2c3d4e5f6a7b8',
          'action': 'sign_in_failed',
          'occurred_at': '2026-10-07T03:00:00Z',
          'outcome': 'failure',
          'category': 'authentication',
          'actor_provenance': 'grounded',
          'correlation_id': 'c1',
        }),
      ]),
  adminAuditEventsProvider.overrideWith((_) async => [
        AdminAuditEvent.fromRow(const {
          'id': 'a1',
          'actor_id': '00000000-0000-0000-0000-00000000aaaa',
          'subject_pseudonym': 'a1b2c3d4e5f6a7b8',
          'action': 'coach_assignment_changed',
          'occurred_at': '2026-10-07T03:00:00Z',
          'outcome': 'success',
          'category': 'administration',
          'actor_provenance': 'grounded',
          'correlation_id': 'c2',
        }),
      ]),
  adminCanUpdateIncidentsProvider.overrideWith((_) async => true),
  adminIncidentsProvider.overrideWith((_) async => [
        AdminIncident.fromRow(const {
          'id': 'i1',
          'summary': '38 failed sign-ins from one network range against '
              'coach accounts in under ten minutes',
          'severity': 'Critical',
          'scope': 'Security',
          'occurred_at': '2026-10-07T03:00:00Z',
        }),
      ]),
];

Future<void> _open(
    WidgetTester t, Widget screen, List<Override> o, ThemeData? theme) async {
  t.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(390, 40000);
  t.platformDispatcher.textScaleFactorTestValue = 1.0;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  await t.pumpWidget(ProviderScope(
      overrides: o, child: MaterialApp(theme: theme, home: screen)));
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  setUpAll(() => GoogleFonts.config.allowRuntimeFetching = false);

  final themes = <String, ThemeData? Function()>{
    'default MaterialApp theme': () => null,
    'TwelveCircleTheme.theme': () => TwelveCircleTheme.theme,
  };
  final controls = <String, (Widget, List<Override>, List<String>)>{
    'Ecosystem': (
      const AdminEcosystemScreen(),
      _ecosystem,
      ['Hide', 'Dismiss', 'Create event', 'Edit event'],
    ),
    'Trust': (
      const AdminTrustScreen(),
      _trust,
      ['Resolve', 'Disable Guardian…'],
    ),
  };

  for (final MapEntry(key: themeName, value: theme) in themes.entries) {
    for (final MapEntry(key: name, value: (screen, o, labels))
        in controls.entries) {
      for (final label in labels) {
        testWidgets('$name · $themeName: "$label" is exactly 44 px tall at 1x',
            (t) async {
          await _open(t, screen, o, theme());
          final button = find.ancestor(
              of: find.text(label), matching: find.byType(TextButton));
          expect(button, findsWidgets, reason: 'premise: "$label" is shown');
          for (final b in button.evaluate()) {
            final size = t.getSize(find.byElementPredicate((e) => e == b));
            // ignore: avoid_print
            print('M24-C2-C8 $name · $themeName · "$label" · $size');
            expect(size.height, AdminDims.sizeControl,
                reason: 'at 1x the action keeps its base 44 px (it was a '
                    'fixed SizedBox(height: 44) before M17-ENG5)');
          }
        });
      }
    }
  }
}
