import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/data/admin_metrics_service.dart';
import 'package:circle_fitness/features/admin/data/admin_trust_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_metrics.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/domain/admin_trust.dart';
import 'package:circle_fitness/features/admin/presentation/admin_chrome.dart';
import 'package:circle_fitness/features/admin/presentation/admin_ecosystem_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_trust_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter/foundation.dart' show describeIdentity;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderFlex;
import 'package:flutter_riverpod/flutter_riverpod.dart' hide describeIdentity;
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';

// Mission 24 · Item 3 · M17-ENG5 (M17 ENG-M17-5 / UX-39): an admin-role fit
// harness.
//
// The fit matrix never covered the role-gated admin tools: the M17 sweep saw
// them as a member, who gets "Not available to your role". This harness
// pumps the two admin screens this batch touches — Ecosystem and Trust — as
// an admin who holds every capability, every area populated, with long
// operator text, at 320–430 dp and 1x–3x text (on a tall window, as the other
// fit tests), and the four dialogs this batch touches (Hide, Edit event,
// Record a resolution, Disable the AI Guardian) on every phone at the phone's
// own height, since a dialog does not scroll with the page. It pins: no
// RenderFlex overflow, no text shrunk, no text cut off by a fixed-size box
// (the M17 fit helpers).
//
// WHAT IT FOUND, AND WHAT WAS FIXED (decision-free layout flexibility, with
// precedent; no copy, no design change at 1x):
//  * all four dialogs overflowed at the bottom on a real phone — Edit event
//    by 274 px at 1x on 320×568 — now `scrollable: true` (P0-FL-58, UX-6);
//  * "Resolve", "Disable Guardian…", "Hide"/"Dismiss", "Create event",
//    "Edit event" and the "Search events" box sat in a fixed 44 px box that
//    cut their text off from 1.3x — now at least 44 px, growing with the
//    text (UX-49/UX-50).
// RECORDED, NOT FIXED: see [_knownOverflows] (rows whose trailing action or
// value is wider than the row at large text: a layout/design choice) and the
// 34 px environment strip at 3x (a fixed AppBar height, the design's).
//
// Fail-first: logs/M17-ENG5_before.log (the three lib files from
// cplus-run/mission24/impl/I3_C/before/).
//
// M24 · batch C2 (REVIEW_I3_C):
//  * C-3: the Create event dialog joins the dialog matrix (it overflowed
//    like Edit event) and is now `scrollable: true` too
//    (cplus-run/mission24/impl/I3_C2/logs/C-3_before.log);
//  * C-4: each recorded site is pinned to the NUMBER of overflows it showed
//    in each of its cells (impl/I3_C/logs/M17-ENG5_after_utc.log), so one
//    more overflow inside a listed row in a listed cell fails too.
//
// SCOPE: Ecosystem and Trust only (the lead's scope for this batch). The
// Admin Console is in m17_compliance_admin_fit_test.dart; QA Center,
// People, Operations, Metrics and Settings are not covered here.
//
// Harness: the real screens, every provider they read overridden, fake
// services. MOCKED.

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

Future<void> _open(WidgetTester t, Widget screen, List<Override> o) async {
  await t.pumpWidget(
      ProviderScope(overrides: o, child: MaterialApp(home: screen)));
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

/// Scrolls the page (built lazily) until [target] is built, then into view.
Future<void> _scrollTo(WidgetTester t, Finder target) async {
  final page = find
      .byWidgetPredicate(
          (w) => w is Scrollable && w.axisDirection == AxisDirection.down)
      .first;
  for (var i = 0; target.evaluate().isEmpty && i < 200; i++) {
    await t.drag(page, const Offset(0, -200));
    await t.pump();
  }
  expect(target, findsWidgets, reason: 'premise: the opener is on the page');
  await t.ensureVisible(target.first);
  await t.pumpAndSettle();
}

/// RECORDED, NOT FIXED (cplus-run/mission24/impl/I3_C/notes.md, M17-ENG5):
/// a row of text with an action or a value at its end, where at large text
/// the end alone is wider than the row. Making room for it (wrapping the
/// action under the text, or similar) is a layout/design choice, not a
/// decision-free fix. Each site is allowed ONLY in the cells it was seen in;
/// anywhere else — or any other overflow — fails.
///
/// A site is the private row widget that owns the overflowing Row, or, for
/// Edit event's date line, the Row holding "Change date" (Create event's:
/// "Choose date") — always a horizontal Flex.
///
/// M24 · C2 · C-4: each cell maps to the EXACT number of overflow reports the
/// site gives there (one per overflowing Row: the moderation queue has three
/// reports, two with Hide and Dismiss, the member's with Dismiss only; Trust
/// lists one security and one audit event). More — or fewer — fails.
final _knownOverflows = <String, Map<(int, double), int>>{
  // Ecosystem · moderation queue: the reporter's words, then Hide / Dismiss.
  'Ecosystem · _ReportRow': {
    (320, 2.0): 2,
    (320, 3.0): 3,
    (360, 2.0): 2,
    (360, 3.0): 2,
    (390, 3.0): 2,
    (430, 3.0): 2,
  },
  // Ecosystem · events directory: the event, then "Edit event".
  'Ecosystem · _EventRow': {
    (320, 2.0): 1,
    (320, 3.0): 1,
    (360, 3.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1,
  },
  // Trust · incidents: the incident, then "Resolve".
  'Trust · _IncidentRow': {(320, 3.0): 1},
  // Trust · security / audit: the action, then its outcome.
  'Trust · _EventRow': {(320, 3.0): 2},
  // Edit event dialog: the date, then "Change date".
  'Edit event · date line': {
    (320, 1.3): 1,
    (320, 2.0): 1,
    (320, 3.0): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (390, 2.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1,
  },
  // M24 · C2 · C-3 · Create event dialog: "No date chosen", then "Choose date"
  // — the same row, and the same cells, as Edit event's (logs/
  // C-3_probe_after_scrollable.log). Recorded, not fixed: a layout choice.
  'Create event · date line': {
    (320, 1.3): 1,
    (320, 2.0): 1,
    (320, 3.0): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (390, 2.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1,
  },
};

/// The recorded site [report] is about, or null.
String? _siteOf(WidgetTester t, String report, String area) {
  final id = RegExp(
          r'The specific RenderFlex in question is:\s*(RenderFlex#[0-9a-f]+)')
      .firstMatch(report)
      ?.group(1);
  if (id == null) return null;
  for (final e in find.bySubtype<Flex>(skipOffstage: false).evaluate()) {
    if (describeIdentity(e.renderObject) != id) continue;
    // Every recorded site is a ROW too wide for its line. A Column (a dialog
    // too tall, a row's own text block) is never one, whatever it holds.
    if ((e.renderObject! as RenderFlex).direction != Axis.horizontal) {
      return null;
    }
    if (find
        .descendant(
            of: find.byElementPredicate((x) => x == e),
            matching: find.text('Change date'))
        .evaluate()
        .isNotEmpty) {
      return 'Edit event · date line';
    }
    if (find
        .descendant(
            of: find.byElementPredicate((x) => x == e),
            matching: find.text('Choose date'))
        .evaluate()
        .isNotEmpty) {
      return 'Create event · date line';
    }
    String? owner;
    e.visitAncestorElements((a) {
      final n = a.widget.runtimeType.toString();
      if (n == '_ReportRow' || n == '_EventRow' || n == '_IncidentRow') {
        owner = '$area · $n';
        return false;
      }
      return true;
    });
    return owner;
  }
  return null;
}

/// No overflow but a recorded one in its own cells; no text shrunk; no text
/// cut off by a fixed-size box ([alsoExempt]: see the 3x note in main).
void _expectFits(WidgetTester t, List<String> seen, Finder surface, String area,
    int w, double s,
    {Set<Type> alsoExempt = const {}}) {
  final unexpected = <String>[];
  final counted = <String, int>{};
  for (final r in overflowsIn(t, seen, surface)) {
    final site = _siteOf(t, r, area);
    if (site != null && (_knownOverflows[site]?.containsKey((w, s)) ?? false)) {
      // ignore: avoid_print
      print('M24-KNOWN-OVERFLOW $site at $w dp ${s}x');
      counted[site] = (counted[site] ?? 0) + 1;
      continue;
    }
    unexpected.add('[${site ?? 'unrecorded site'}] $r');
  }
  expect(unexpected, isEmpty, reason: 'a row overflowed');
  // C-4: every site recorded for this surface and cell gives exactly its
  // recorded number of overflows — one more Row overflowing inside a listed
  // row fails, and so does one fewer (then the record is out of date).
  // M24 · C3 · C2-R6: the two directions say different things. Fewer is
  // usually harmless (a Flutter or font change made a row that overflowed by
  // a few px fit): lower THAT cell, and its register row. More is a new
  // overflow. Neither is a reason to raise counts wholesale.
  for (final MapEntry(key: site, value: cells) in _knownOverflows.entries) {
    if (!site.startsWith('$area · ') || !cells.containsKey((w, s))) continue;
    final got = counted[site] ?? 0;
    final want = cells[(w, s)]!;
    expect(got, want,
        reason: got < want
            ? '$site at $w dp ${s}x: fewer than recorded: the record is out '
                'of date — update the pin and the register'
            : '$site at $w dp ${s}x: more than recorded: new overflow');
  }
  expectTextNotShrunk(t, surface, s);
  expectNoTextClipped(t, surface, alsoExempt: alsoExempt);
}

void main() {
  setUp(() => setFailureSink((_) {}));
  tearDown(resetFailureSink);

  final screens = <String, (Widget, List<Override>, List<String>)>{
    'Ecosystem': (
      const AdminEcosystemScreen(),
      _ecosystem,
      ['Edit event', 'Create event', 'Hide', 'Dismiss', _longReason],
    ),
    'Trust': (
      const AdminTrustScreen(),
      _trust,
      ['Resolve', 'Disable Guardian…', 'Policies active', 'subject a1b2c3d4'],
    ),
  };

  for (final MapEntry(key: name, value: (screen, o, premises))
      in screens.entries) {
    group(name, () {
      for (final w in fitPhones.keys) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk or cut off',
              (t) async {
            final seen = recordOverflows();
            fitWindow(t, w, 40000, s);
            await _open(t, screen, o);
            for (final p in premises) {
              expect(find.textContaining(p), findsWidgets,
                  reason: 'premise: "$p" is shown (an admin with every '
                      'capability, every area populated)');
            }
            _expectFits(t, seen, find.byWidget(screen), name, w, s,
                // The environment strip is the design's fixed 34px AppBar
                // bottom (COMPONENTS.md, maxLines 1): at 3x its line is taller
                // than the strip. A fixed AppBar height is the design's;
                // recorded, not changed. Printed as M18-EXEMPT-CUT.
                alsoExempt: s >= 3.0 ? {AdminEnvironmentStrip} : const {});
          });
        }
      }
    });
  }

  // The four dialogs this batch touches, on every phone at its own height —
  // and (M24 · C2 · C-3) Create event, the same kind of form as Edit event.
  final dialogs = <String, (Widget, List<Override>, String, String)>{
    'Create event': (
      const AdminEcosystemScreen(),
      _ecosystem,
      'Create event',
      'No date chosen'
    ),
    'Hide this content?': (
      const AdminEcosystemScreen(),
      _ecosystem,
      'Hide',
      'Hide this content?'
    ),
    'Edit event': (
      const AdminEcosystemScreen(),
      _ecosystem,
      'Edit event',
      'Change date'
    ),
    'Record a resolution': (
      const AdminTrustScreen(),
      _trust,
      'Resolve',
      'Record a resolution'
    ),
    'Disable the AI Guardian?': (
      const AdminTrustScreen(),
      _trust,
      'Disable Guardian…',
      'Disable the AI Guardian?'
    ),
  };

  for (final MapEntry(key: name, value: (screen, o, opener, premise))
      in dialogs.entries) {
    group('dialog · $name', () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets(
              '$w×${h.toInt()} dp at ${s}x: fits, nothing shrunk or cut off',
              (t) async {
            final seen = recordOverflows();
            // The phone's own height: a dialog does not scroll with the page,
            // so the window is its real limit.
            fitWindow(t, w, h, s);
            await _open(t, screen, o);
            await _scrollTo(t, find.text(opener));
            // The page's own rows are the screen tests' business.
            seen.clear();
            await t.tap(find.text(opener).first);
            await t.pumpAndSettle();
            expect(find.text(premise), findsOneWidget, reason: 'premise');
            _expectFits(t, seen, find.byType(AlertDialog), name, w, s);
          });
        }
      }
    });
  }
}
