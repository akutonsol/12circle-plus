import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/data/admin_metrics_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_metrics.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/domain/admin_trust.dart';
import 'package:circle_fitness/features/admin/presentation/admin_chrome.dart';
import 'package:circle_fitness/features/admin/presentation/admin_metrics_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_operations_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_people_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_settings_screen.dart';
import 'package:circle_fitness/features/admin/presentation/exercise_review_screen.dart';
import 'package:circle_fitness/features/admin/presentation/observability_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/content_review_queue_screen.dart';
import 'package:circle_fitness/features/exercise_database/presentation/exercise_content_center_screen.dart';
import 'package:circle_fitness/features/exercise_database/presentation/intelligence_review_screen.dart';
import 'package:circle_fitness/features/exercise_database/presentation/mie_debugger_screen.dart';
import 'package:circle_fitness/features/qa/domain/qa_suites.dart';
import 'package:circle_fitness/features/qa/presentation/qa_center_screen.dart';
import 'package:flutter/foundation.dart' show describeIdentity;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show RenderFittedBox, RenderFlex, RenderParagraph;
import 'package:flutter_riverpod/flutter_riverpod.dart' hide describeIdentity;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 24 · Item 4 · X4 · M17-ENG5 remainder (M17 ENG-M17-5 / UX-39; M17
// LEDGER_M17:99): an admin-role fit harness for the internal tools the first
// harness (m24_i3_m17eng5_admin_tools_fit_test.dart: Ecosystem, Trust) and
// m17_compliance_admin_fit_test.dart (the Admin Console) do not cover.
//
// M17's sweep pumped these as a member: the five behind the shared role gate
// (role_gate.dart `roleGate`) drew their refusal or a spinner and nothing of
// the tool was measured (Observability says "Admins only."; the four content
// tools, Review Queue, Knowledge Review, Content Center and the MIE debugger,
// say "Admins & content managers only."); Exercise Review has no client-side
// gate; QA Center drew and overflowed. (M25 · X4-R5: this said "the six",
// all "Admins only.".) Here every admin / internal-tool
// route in app_router.dart that no fit test covers is pumped as a signed-in
// ADMIN whose role the gate has confirmed, every read answered with
// populated rows and long operator text:
//   /qa-center (debug-only)           QaCenterScreen
//   /mie-debugger (debug-only)        MieDebuggerScreen
//   /observability                    ObservabilityScreen
//   /content-review                   ContentReviewQueueScreen
//   /knowledge-review                 IntelligenceReviewScreen
//   /content-center                   ExerciseContentCenterScreen
//   /admin-exercise-review            ExerciseReviewScreen
//   /admin-people, /admin-operations, /admin-settings, /admin-metrics
// (/admin-dashboard, /admin-ecosystem, /admin-trust: the two tests above.
// /vendor-portal is the vendor's own portal, not an internal tool.)
//
// Matrix (the lead's brief): phones 320 / 375 / 390 dp × text 1.0 / 1.3 /
// 2.0x, on a tall window as the other fit tests (everything laid out and
// painted). M25 · W8 · BACKLOG_ADD#26: and 360 / 430 dp and 3.0x (the first
// harness's matrix), so 5 phones × 4 scales. It pins, as the first harness
// does: no RenderFlex overflow but
// the RECORDED ones, each to its exact count in each of its cells; no text
// shrunk; no text cut off by a fixed-size box.
//
// RECORDED, NOT FIXED: see [_knownOverflows] and [_knownCut]. These are
// internal tools (QA Center and the MIE debugger are not in a release build);
// a layout change is an owner decision unless 1x stays identical and an
// approved precedent applies, and none of these is a dialog (I3_C's
// scrollable-dialog precedent). The register is
// cplus-run/mission24/impl/I4_X4/notes.md (M17-ENG5).
//
// M25 · W8 · BACKLOG_ADD#26: three states reached only by acting are now
// pumped on the same matrix (group "after an action"): QA Center with a module
// expanded, the MIE debugger's decision trace, and People's "Edit profile"
// dialog (the one dialog these tools open). NOT COVERED: QA Center after a
// run (a run calls the live checks of qa_suites.dart), the MIE debugger's AI
// explanation (an Edge Function), and the SnackBars after an action.
//
// M25 · W8 · REVIEW_I4_X4: X4-R2 (QA Center's ListTile debug reports pinned
// by structure, not by build count), X4-R3 (a FittedBox only where it is the
// stated backstop: Observability's figure tiles), X4-R5 (comments), X4-R7
// (every failure the screens record is collected and must be the recorded
// set: none).
//
// Harness: the real screens; the role confirmed for the signed-in account;
// the admin providers overridden; the content tools' CustomExerciseService
// against a fake PostgREST. MOCKED.

const _uid = '00000000-0000-4000-8000-0000000e4e55';

const _longName = 'Single-Arm Landmine Rotational Press to Lateral Lunge';

/// Answers RPCs by name (a POST to `/rest/v1/rpc/<name>`); tables as
/// [RowCheckingPostgrest] does ([reads]).
class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);
  final rpcAnswers = <String, Object?>{};

  @override
  void reset() {
    super.reset();
    rpcAnswers.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final name = request.url.pathSegments.last;
    if (request.method == 'POST' &&
        request.url.path.contains('/rpc/') &&
        rpcAnswers.containsKey(name)) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(rpcAnswers[name]))), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

Map<String, Object?> _exercise(String id, String name) => {
      'id': id,
      'name': name,
      'muscle_group': 'Full body (anti-rotation)',
      'equipment': 'Landmine and barbell',
      'content_status': 'under_review',
      'difficulty': 'intermediate',
      'category': 'strength',
      'description': 'A standing press that rotates the trunk and steps '
          'into a lateral lunge, loading the hips and shoulders together.',
      'ai_confidence': 82,
      'instructions': [
        'Set the barbell in a landmine and stand side-on to it.',
        'Press the sleeve up and across while rotating through the hips.',
      ],
      'coaching_cues': ['Brace before you rotate', 'Drive through the heel'],
      'common_mistakes': ['Rotating from the lower back'],
      'beginner_modification': 'Half-kneeling landmine press, no lunge.',
      'advanced_progression': 'Add a pause in the lunge at full depth.',
      'alternatives': ['Cable woodchop', 'Half-kneeling press'],
      'image_url': 'https://example.invalid/a.jpg',
      'video_variants': [],
      'secondary_muscles': ['Obliques'],
      'tags': ['rotation'],
      'submission_status': 'pending',
    };

void _populate(_Server s) {
  s.reads
    ..['exercises'] = [
      _exercise('ex-1', _longName),
      _exercise('ex-2', 'Goblet Squat'),
    ]
    ..['custom_exercises'] = [
      _exercise('cx-1', _longName),
      _exercise('cx-2', 'Tempo Push-up'),
    ]
    ..['workout_programs'] = List.filled(3, const {'id': 'p'})
    ..['decision_traces'] = List.filled(4, const {'id': 'd'})
    ..['predictions'] = [
      {'id': 'p1', 'confidence': 78},
      {'id': 'p2', 'confidence': 64},
    ]
    ..['communications'] = List.filled(5, const {'id': 'c'})
    ..['weekly_feedback'] = [
      {'completion_pct': 81},
      {'completion_pct': 67},
    ];
  s.rpcAnswers
    ..['exercise_certification'] = {
      'overall_pct': 62,
      'projected_pct': 88,
      'workout_builder': true,
      'proj_workout_builder': true,
      'proj_program_generator': true,
      'proj_ai_coach': true,
      'proj_self_guided': true,
    }
    ..['movement_graph'] = {
      'relationships': [
        {'relationship': 'REGRESSION', 'to': 'Half-Kneeling Landmine Press'},
        {'relationship': 'PROGRESSION', 'to': 'Landmine Thruster'},
        {'relationship': 'SUBSTITUTE', 'to': 'Cable Woodchop'},
      ],
    }
    ..['intelligence_review_queue'] = [
      {
        'exercise_id': 'ex-1',
        'name': _longName,
        'confidence': 71,
        'low_conf_count': 3,
        'status': 'needs_review',
      },
    ]
    ..['attribute_review_state'] = {
      'movement_pattern': {'confidence': 58, 'review_status': 'pending'},
      'primary_joint_actions': {'confidence': 74, 'review_status': 'pending'},
      'stability_demand': {'confidence': 93, 'review_status': 'auto'},
    }
    ..['exercise_content_stats'] = {
      'published': 1240,
      'approved': 312,
      'under_review': 87,
      'ai_generated': 145,
      'needs_revision': 23,
      'draft': 410,
    }
    ..['certification_summary'] = {
      'total': 2217,
      'avg_overall': 71.4,
      'workout_builder': 1802,
      'program_generator': 1644,
      'ai_coach': 1530,
      'self_guided': 1720,
      'coach_guided': 1990,
      'marketplace': 1210,
      'premium_content': 840,
      'voice_coaching': 405,
      'wearables': 120,
    }
    ..['movement_graph_stats'] = {
      'nodes': 2217,
      'edges': 9431,
      'edges_pending': 312,
      'warmup_edges': 640,
      'edges_by_type': {
        'REGRESSION': 3100,
        'PROGRESSION': 2950,
        'SUBSTITUTE': 2741,
        'WARMUP_FOR': 640,
      },
    }
    ..['intelligence_stats'] = {
      'total_exercises': 2217,
      'profiled': 1980,
      'engine_ready': 1712,
      'approved': 1400,
      'under_review': 312,
      'ai_generated': 268,
      'draft': 237,
      'avg_confidence': 84,
    }
    ..['decision_analytics'] = {
      'avg_recovery': 72,
      'most_triggered_rule': 'deload_after_three_missed_sessions_in_a_row',
      'most_rejected_exercise': _longName,
    };
}

class _Metrics implements AdminMetricsService {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

AdminAuditEvent _audit(String id, String action) => AdminAuditEvent.fromRow({
      'id': id,
      'actor_id': '00000000-0000-0000-0000-00000000aaaa',
      'subject_pseudonym': 'a1b2c3d4e5f6a7b8',
      'action': action,
      'occurred_at': '2026-10-07T03:00:00Z',
      'outcome': 'failure',
      'category': 'authentication',
      'actor_provenance': 'grounded',
      'correlation_id': 'c-$id',
    });

final _admin = <Override>[
  adminMetricsServiceProvider.overrideWithValue(_Metrics()),
  adminActivityOverviewProvider
      .overrideWith((_) async => AdminActivityOverview.fromRow(const {
            'session_users_today': 3456,
            'session_users_week': 12345,
            'session_users_month': 45678,
            'session_users_prev_month': 43210,
            'signin_users_today': 2345,
            'signin_users_week': 9876,
            'signin_users_month': 34567,
            'signin_users_prev_month': 32109,
            'sessions_today': 7890,
            'sessions_month': 234567,
            'day_start': '2026-10-07T00:00:00Z',
            'week_start': '2026-10-05T00:00:00Z',
            'month_start': '2026-10-01T00:00:00Z',
            'window_timezone': 'Europe/London',
          })),
  adminUserOverviewProvider
      .overrideWith((_) async => AdminUserOverview.fromRow(const {
            'users_total': 128456,
            'clients_total': 98012,
            'coaches_total': 1204,
            'vendors_total': 87,
            'coaches_active_this_month': 1103,
            'coaches_no_client_this_month': 101,
            'coach_clients_served': 22104,
            'coach_clients_per_active_coach': 20.04,
            'age_18_30': 40211,
            'age_30_45': 51234,
            'age_45_60': 20345,
            'age_unknown': 16666,
            'age_out_of_range': 12,
          })),
  adminUserDirectoryProvider.overrideWith((_) async => [
        AdminUserDirectoryEntry.fromRow(const {
          'id': 'u1',
          'first_name': 'Maximiliana',
          'last_name': 'Featherstonehaugh-Okonkwo',
          'email': 'maximiliana.featherstonehaugh-okonkwo@example.invalid',
          'role': 'client',
          'membership_tier': 'premium',
          'onboarding_complete': true,
          'created_at': '2026-10-07T03:00:00Z',
        }),
        AdminUserDirectoryEntry.fromRow(const {
          'id': 'u2',
          'first_name': 'Jo',
          'last_name': 'Park',
          'email': 'jo@example.invalid',
          'role': 'coach',
          'membership_tier': 'core',
          'onboarding_complete': false,
          'created_at': '2026-10-01T03:00:00Z',
        }),
      ]),
  adminCanUpdateUsersProvider.overrideWith((_) async => true),
  adminEventsOverviewProvider
      .overrideWith((_) async => AdminEventsOverview.fromRow(const {
            'events_total': 4567,
            'event_registrations_total': 123456,
            'event_registrations_attended': 98765,
            'event_attendance_rate_pct': 80.0,
            'event_registrations_30d': 23456,
          })),
  adminCommunityOverviewProvider
      .overrideWith((_) async => AdminCommunityOverview.fromRow(const {
            'pods_total': 1284,
            'pods_active': 1102,
            'community_groups_total': 356,
            'posts_total': 9876543,
            'posts_visible': 9870001,
            'reports_open': 3,
          })),
  adminRevenueOverviewProvider.overrideWith((_) async => null),
  adminReleaseStatusProvider
      .overrideWith((_) async => AdminReleaseStatus.fromRow(const {
            'release_version': '4.2.0',
            'environment': 'staging',
            'ci_status': 'Passing',
            'ci_checks_passed': 41,
            'ci_checks_total': 42,
            'ci_source': 'run 43520611122',
            'ci_recorded_at': '2026-10-07T00:00:00Z',
            'gate_verdict': 'FAIL',
            'gates_pass': 5,
            'gates_partial': 2,
            'gates_fail': 8,
            'gates_total': 15,
            'gate_source': 'RELEASE_GATES.md',
            'gate_recorded_at': '2026-10-07T00:00:00Z',
          })),
  adminWearableConnectionsProvider
      .overrideWith((_) async => AdminWearableConnections.fromRows(const [
            {'provider': 'whoop', 'connected': true},
            {'provider': 'garmin', 'connected': true},
            {'provider': 'apple_health', 'connected': true},
          ])),
  adminSecurityEventsProvider
      .overrideWith((_) async => [_audit('s1', 'sign_in_failed')]),
  adminAuditEventsProvider
      .overrideWith((_) async => [_audit('a1', 'coach_assignment_changed')]),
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
  adminRoleCapabilitiesProvider.overrideWith((_) async => [
        for (final r in const ['trust_lead', 'operations_lead', 'support'])
          for (final a in const ['Community', 'Events', 'Security'])
            AdminRoleCapability.fromRow(
                {'admin_role': r, 'area': a, 'verb': 'view'}),
      ]),
  adminAdministratorCountProvider.overrideWith((_) async => 12),
  adminPlatformSettingsProvider.overrideWith((_) async => [
        AdminPlatformSetting.fromRow(const {
          'key': 'ai_guardian.default_state',
          'value': 'Active',
          'updated_at': '2026-10-07T03:00:00Z',
        }),
        AdminPlatformSetting.fromRow(const {
          'key': 'commission.default_rate',
          'value': '0.15',
          'updated_at': '2026-10-07T03:00:00Z',
        }),
      ]),
];

/// Every tool: the screen, and texts that show it was drawn for an admin with
/// every area populated (premises).
final _screens = <String, (Widget, List<String>)>{
  'QA Center': (
    const QaCenterScreen(),
    [
      'PLATFORM CERTIFICATION',
      'RELEASE CERTIFICATION',
      'MODULE HEALTH',
      'Run All Tests',
      'Connected',
      'No runs yet'
    ],
  ),
  'MIE Debugger': (
    const MieDebuggerScreen(),
    ['CONTEXT', 'Generate & trace'],
  ),
  'Observability': (
    const ObservabilityScreen(),
    [
      'PROGRAMS GENERATED',
      'Most triggered rule',
      'deload_after_three_missed_sessions_in_a_row'
    ],
  ),
  'Review Queue': (
    const ContentReviewQueueScreen(),
    [_longName, 'CERTIFICATION', 'MOVEMENT GRAPH', 'Approving unlocks'],
  ),
  'Knowledge Review': (
    const IntelligenceReviewScreen(),
    [_longName, 'movement pattern', 'Finalize profile'],
  ),
  'Content Center': (
    const ExerciseContentCenterScreen(),
    ['MODULE CERTIFICATION', 'Workout Builder'],
  ),
  'Exercise Review': (
    const ExerciseReviewScreen(),
    [_longName, 'Approve', 'Reject'],
  ),
  'People': (
    const AdminPeopleScreen(),
    ['Featherstonehaugh-Okonkwo'],
  ),
  'Operations': (
    const AdminOperationsScreen(),
    ['4.2.0'],
  ),
  'Settings': (
    const AdminSettingsScreen(),
    ['ROLES & PERMISSIONS', 'ai_guardian.default_state'],
  ),
  'Metrics': (
    const AdminMetricsScreen(),
    ['Metrics', '128,456'],
  ),
};

/// The phones and text scales (the lead's brief for this harness).
const _phones = [320, 360, 375, 390, 430];
const _scales = [1.0, 1.3, 2.0, 3.0];

/// RECORDED, NOT FIXED (impl/I4_X4/notes.md, M17-ENG5): a Row too wide for
/// its line, allowed ONLY in the cells it was seen in, each cell to the EXACT
/// number of overflow reports it gave there. Anywhere else — or any other
/// overflow — fails. A site is `<tool> · Row "<its first text>"`.
final _knownOverflows = <String, Map<(int, double), int>>{
  // QA Center (debug-only). M17 (LEDGER_M17:99) saw the release header from
  // 1x and the run buttons / category rows from 1.3x-2x: the same sites.
  // The release header and each category row: a label, then fixed-width
  // bars and badges; the hero: the score, then its badge; a run button: an
  // icon and its label in a min-size Row.
  'QA Center · Row "RELEASE CERTIFICATION"': {
    (320, 1.0): 1,
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 1.0): 1,
    (375, 1.3): 1,
    (375, 2.0): 1,
    (390, 1.0): 1,
    (390, 1.3): 1,
    (390, 2.0): 1
  },
  'QA Center · Row "Coaching Modes"': {
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 2.0): 1,
    (390, 2.0): 1
  },
  'QA Center · Row "Data Integrity"': {
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 2.0): 1,
    (390, 2.0): 1
  },
  'QA Center · Row "Content Quality"': {
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 2.0): 1,
    (390, 2.0): 1
  },
  'QA Center · Row "—"': {(320, 2.0): 1},
  'QA Center · Row "Run All Tests"': {
    (320, 2.0): 1,
    (375, 2.0): 1,
    (390, 2.0): 1
  },
  'QA Center · Row "User Journeys"': {
    (320, 2.0): 1,
    (375, 2.0): 1,
    (390, 2.0): 1
  },
  'QA Center · Row "Entitlements"': {
    (320, 2.0): 1,
    (375, 2.0): 1,
    (390, 2.0): 1
  },
  'QA Center · Row "MODULE HEALTH"': {(320, 2.0): 1},
  // Content review queue: the action bar (Revise / Approve / Publish), the
  // certification pills (CURRENT -> AFTER APPROVAL), the position header
  // ("1 of 2", then the AI confidence) and the module chips' rows.
  'Review Queue · Row "Revise"': {
    (320, 1.0): 1,
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 1.3): 1,
    (375, 2.0): 1,
    (390, 1.3): 1,
    (390, 2.0): 1
  },
  'Review Queue · Row "Approve"': {
    (320, 1.0): 1,
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 1.0): 1,
    (375, 1.3): 1,
    (375, 2.0): 1,
    (390, 1.0): 1,
    (390, 1.3): 1,
    (390, 2.0): 1
  },
  'Review Queue · Row "Publish"': {
    (320, 1.0): 1,
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 1.0): 1,
    (375, 1.3): 1,
    (375, 2.0): 1,
    (390, 1.0): 1,
    (390, 1.3): 1,
    (390, 2.0): 1
  },
  'Review Queue · Row "CURRENT"': {
    (320, 1.0): 1,
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 1.3): 1,
    (375, 2.0): 1,
    (390, 1.3): 1,
    (390, 2.0): 1
  },
  'Review Queue · Row "1 of 2"': {
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 1.3): 1,
    (375, 2.0): 1,
    (390, 1.3): 1,
    (390, 2.0): 1
  },
  'Review Queue · Row "Workout Builder"': {
    (320, 2.0): 1,
    (375, 2.0): 1,
    (390, 2.0): 1
  },
  'Review Queue · Row "Program Gen"': {(320, 2.0): 1},
  'Review Queue · Row "Self-Guided"': {(320, 2.0): 1},
  'Review Queue · Row "Coach-Guided"': {(320, 2.0): 1},
  'Review Queue · Row "Marketplace"': {(320, 2.0): 1},
  // Knowledge review: the position header, and each attribute card's status
  // row (its review status, then its actions); two cards are pending.
  'Knowledge Review · Row "1 of 1"': {
    (320, 1.0): 1,
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 1.0): 1,
    (375, 1.3): 1,
    (375, 2.0): 1,
    (390, 1.0): 1,
    (390, 1.3): 1,
    (390, 2.0): 1
  },
  'Knowledge Review · Row "pending"': {
    (320, 1.0): 2,
    (320, 1.3): 2,
    (320, 2.0): 2,
    (375, 1.0): 2,
    (375, 1.3): 2,
    (375, 2.0): 2,
    (390, 1.0): 2,
    (390, 1.3): 2,
    (390, 2.0): 2
  },
  'Knowledge Review · Row "auto"': {
    (320, 1.0): 1,
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 1.0): 1,
    (375, 1.3): 1,
    (375, 2.0): 1,
    (390, 1.0): 1,
    (390, 1.3): 1,
    (390, 2.0): 1
  },
  // Content center: section headers with a figure or an action at their
  // end, and the enrichment row.
  'Content Center · Row "88%"': {
    (320, 1.0): 1,
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 1.0): 1,
    (375, 1.3): 1,
    (375, 2.0): 1,
    (390, 1.0): 1,
    (390, 1.3): 1,
    (390, 2.0): 1
  },
  'Content Center · Row "MODULE CERTIFICATION"': {
    (320, 1.0): 1,
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 1.0): 1,
    (375, 1.3): 1,
    (375, 2.0): 1,
    (390, 1.0): 1,
    (390, 1.3): 1,
    (390, 2.0): 1
  },
  'Content Center · Row "MOVEMENT INTELLIGENCE ENGINE"': {
    (320, 1.0): 1,
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 1.0): 1,
    (375, 1.3): 1,
    (375, 2.0): 1,
    (390, 1.0): 1,
    (390, 1.3): 1,
    (390, 2.0): 1
  },
  'Content Center · Row "PROGRAMMING INTELLIGENCE"': {
    (320, 1.0): 1,
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 1.0): 1,
    (375, 1.3): 1,
    (375, 2.0): 1,
    (390, 1.0): 1,
    (390, 1.3): 1,
    (390, 2.0): 1
  },
  'Content Center · Row "Library complete"': {
    (320, 1.3): 1,
    (320, 2.0): 1,
    (375, 2.0): 1,
    (390, 2.0): 1
  },
  // Global library review: each submission's media chips (two submissions).
  'Exercise Review · Row "Image"': {
    (320, 1.3): 2,
    (320, 2.0): 2,
    (375, 2.0): 2,
    (390, 2.0): 2
  },
  // People: each directory row (the name, then the role and actions).
  'People · Row "Maximiliana Featherstonehaugh-Ok…"': {(320, 2.0): 1},
  'People · Row "Jo Park"': {(320, 2.0): 1},
};

/// RECORDED, NOT FIXED: text laid out shorter than its lines need (cut off
/// by a fixed-size box; Flutter reports no overflow for that), as
/// `expectNoTextClipped` measures it — the EXACT texts, per tool and cell.
/// Anywhere else, any other text, or one more or fewer, fails.
/// Admin Settings' cross-links at 2x: each sits in a fixed 44 px box
/// (`AdminCrossLink`, admin_chrome.dart; M25 · X4-R5: this named
/// admin_settings_screen.dart, which only places them), and its label needs
/// two lines. The same 17 links on every phone at 2x (ten "View audit history
/// →", seven named).
const _settingsLinksCut = [
  'Operations → Integrations →',
  'Operations → System events →',
  'Trust → AI Guardian →',
  'Trust → Audit logs →',
  'Trust → Authorization →',
  'Trust → Authorization →',
  'Trust → Security →',
  'View audit history →',
  'View audit history →',
  'View audit history →',
  'View audit history →',
  'View audit history →',
  'View audit history →',
  'View audit history →',
  'View audit history →',
  'View audit history →',
  'View audit history →',
];

final _knownCut = <String, Map<(int, double), List<String>>>{
  'Settings': {
    (320, 2.0): _settingsLinksCut,
    (375, 2.0): _settingsLinksCut,
    (390, 2.0): _settingsLinksCut,
  },
};

/// RECORDED, NOT FIXED (M25 · W8 · BACKLOG_ADD#26): what the wider matrix
/// (360 / 430 dp, 3x) and the states reached by acting found, pinned exactly
/// as the M24 cells above and by the same rules (owner layout items; not
/// fixed here: a test batch changes no layout). They only ADD cells: no M24
/// cell is in them (checked by "M25 pins add cells, never change one").
/// Taken from the probe's M24-X4-OVERFLOW / M24-X4-CUT lines (W8
/// logs/ENG5_probe2.log). The comment over each site is where its Row is
/// made, for the register (never matched on: lines move).
///
/// At 3x, on every phone, the development-environment strip's text
/// ([_devBanner]: `AdminEnvironmentStrip`, a fixed 34 px, admin_chrome.dart)
/// is cut on the screens that show it;
/// People's "Edit profile" buttons are cut at 3x; Settings' cross-links are
/// cut at 2x on 360 / 430 dp as on the M24 phones.
const _devBanner = AdminEnvironmentStrip.devText;

final _knownOverflowsM25 = <String, Map<(int, double), int>>{
  // qa_center_screen.dart:340
  'QA Center · Row "—"': {
    (320, 3.0): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1
  },
  // qa_center_screen.dart:463
  'QA Center · Row "Run All Tests"': {
    (320, 3.0): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1
  },
  // qa_center_screen.dart:463
  'QA Center · Row "Coaching Modes"': {
    (320, 3.0): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // qa_center_screen.dart:463
  'QA Center · Row "Data Integrity"': {
    (320, 3.0): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // qa_center_screen.dart:463
  'QA Center · Row "User Journeys"': {
    (320, 3.0): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1
  },
  // qa_center_screen.dart:463
  'QA Center · Row "Content Quality"': {
    (320, 3.0): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // qa_center_screen.dart:463
  'QA Center · Row "Entitlements"': {
    (320, 3.0): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1
  },
  // qa_center_screen.dart:463
  'QA Center · Row "Database"': {
    (320, 3.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1
  },
  // qa_center_screen.dart:463
  'QA Center · Row "Scoring"': {(320, 3.0): 1},
  // qa_center_screen.dart:258
  'QA Center · Row "RELEASE CERTIFICATION"': {
    (320, 3.0): 1,
    (360, 1.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 1.0): 1,
    (430, 1.3): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // qa_center_screen.dart:215
  'QA Center · Row "MODULE HEALTH"': {
    (320, 3.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1
  },
  // mie_debugger_screen.dart:128
  'MIE Debugger · Row "Recovery"': {
    (320, 3.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1
  },
  // content_review_queue_screen.dart:268
  'Review Queue · Row "1 of 2"': {
    (320, 3.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // content_review_queue_screen.dart:372
  'Review Queue · Row "Revise"': {
    (320, 3.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 1.3): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // content_review_queue_screen.dart:372
  'Review Queue · Row "Approve"': {
    (320, 3.0): 1,
    (360, 1.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 1.3): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // content_review_queue_screen.dart:372
  'Review Queue · Row "Publish"': {
    (320, 3.0): 1,
    (360, 1.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 1.3): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // content_review_queue_screen.dart:168
  'Review Queue · Row "CURRENT"': {
    (320, 3.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // content_review_queue_screen.dart:202
  'Review Queue · Row "Workout Builder"': {
    (320, 3.0): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1
  },
  // content_review_queue_screen.dart:202
  'Review Queue · Row "Program Gen"': {
    (320, 3.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1
  },
  // content_review_queue_screen.dart:202
  'Review Queue · Row "AI Coach"': {(320, 3.0): 1},
  // content_review_queue_screen.dart:202
  'Review Queue · Row "Self-Guided"': {
    (320, 3.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1
  },
  // content_review_queue_screen.dart:202
  'Review Queue · Row "Coach-Guided"': {
    (320, 3.0): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1
  },
  // content_review_queue_screen.dart:202
  'Review Queue · Row "Marketplace"': {
    (320, 3.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1
  },
  // content_review_queue_screen.dart:202
  'Review Queue · Row "Premium"': {(320, 3.0): 1},
  // intelligence_review_screen.dart:174
  'Knowledge Review · Row "1 of 1"': {
    (320, 3.0): 1,
    (360, 1.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 1.0): 1,
    (430, 1.3): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // intelligence_review_screen.dart:219
  'Knowledge Review · Row "pending"': {
    (320, 3.0): 2,
    (360, 1.0): 2,
    (360, 1.3): 2,
    (360, 2.0): 2,
    (360, 3.0): 2,
    (375, 3.0): 2,
    (390, 3.0): 2,
    (430, 1.3): 2,
    (430, 2.0): 2,
    (430, 3.0): 2
  },
  // intelligence_review_screen.dart:219
  'Knowledge Review · Row "auto"': {
    (320, 3.0): 1,
    (360, 1.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 1.0): 1,
    (430, 1.3): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // exercise_content_center_screen.dart:349
  'Content Center · Row "88%"': {
    (320, 3.0): 1,
    (360, 1.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 1.0): 1,
    (430, 1.3): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // exercise_content_center_screen.dart:369
  'Content Center · Row "Library complete"': {
    (320, 3.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // exercise_content_center_screen.dart:418
  'Content Center · Row "MODULE CERTIFICATION"': {
    (320, 3.0): 1,
    (360, 1.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 1.3): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // exercise_content_center_screen.dart:451
  'Content Center · Row "MOVEMENT INTELLIGENCE ENGINE"': {
    (320, 3.0): 1,
    (360, 1.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 1.0): 1,
    (430, 1.3): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // exercise_content_center_screen.dart:544
  'Content Center · Row "PROGRAMMING INTELLIGENCE"': {
    (320, 3.0): 1,
    (360, 1.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 1.0): 1,
    (430, 1.3): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // exercise_review_screen.dart:163
  'Exercise Review · Row "Image"': {
    (320, 3.0): 2,
    (360, 2.0): 2,
    (360, 3.0): 2,
    (375, 3.0): 2,
    (390, 3.0): 2,
    (430, 3.0): 2
  },
  // admin_people_screen.dart:305
  'People · Row "Maximiliana Featherstonehaugh-Ok…"': {
    (320, 3.0): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1
  },
  // admin_people_screen.dart:305
  'People · Row "Jo Park"': {
    (320, 3.0): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1,
    (430, 3.0): 1
  },
  // admin_metric_tile.dart:127
  'Metrics · Row "This month · Sessions"': {(320, 3.0): 1},
  // admin_metric_tile.dart:127
  'Metrics · Row "This month · Sign-ins"': {(320, 3.0): 1},
  // mie_debugger_screen.dart:184
  'MIE Debugger (trace) · Row "DECISION TRACE"': {
    (320, 1.0): 1,
    (320, 1.3): 1,
    (320, 2.0): 1,
    (320, 3.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 1.3): 1,
    (375, 2.0): 1,
    (375, 3.0): 1,
    (390, 1.3): 1,
    (390, 2.0): 1,
    (390, 3.0): 1,
    (430, 1.3): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // mie_debugger_screen.dart:239
  'MIE Debugger (trace) · Row "AI EXPLANATION"': {
    (320, 1.0): 1,
    (320, 1.3): 1,
    (320, 2.0): 1,
    (320, 3.0): 1,
    (360, 1.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 1.0): 1,
    (375, 1.3): 1,
    (375, 2.0): 1,
    (375, 3.0): 1,
    (390, 1.0): 1,
    (390, 1.3): 1,
    (390, 2.0): 1,
    (390, 3.0): 1,
    (430, 1.3): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // mie_debugger_screen.dart:298
  'MIE Debugger (trace) · Row "RECOVERY_LOW_SPINAL_LOAD"': {
    (320, 1.3): 1,
    (320, 2.0): 1,
    (320, 3.0): 1,
    (360, 1.3): 1,
    (360, 2.0): 1,
    (360, 3.0): 1,
    (375, 2.0): 1,
    (375, 3.0): 1,
    (390, 2.0): 1,
    (390, 3.0): 1,
    (430, 2.0): 1,
    (430, 3.0): 1
  },
  // mie_debugger_screen.dart:289
  'MIE Debugger (trace) · Row "Single-Arm Landmine Rotational P…"': {
    (320, 3.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1
  },
  // mie_debugger_screen.dart:289
  'MIE Debugger (trace) · Row "Barbell Back Squat"': {
    (320, 3.0): 1,
    (360, 3.0): 1,
    (375, 3.0): 1,
    (390, 3.0): 1
  },
};

final _knownCutM25 = <String, Map<(int, double), List<String>>>{
  'QA Center': {
    (430, 2.0): ['Content Quality'],
  },
  'Content Center': {
    (320, 3.0): ['No enrichment runs yet'],
    (360, 3.0): ['No enrichment runs yet'],
    (375, 3.0): ['No enrichment runs yet'],
    (390, 3.0): ['No enrichment runs yet'],
    (430, 3.0): ['No enrichment runs yet'],
  },
  'People': {
    (320, 3.0): [_devBanner, 'Edit profile', 'Edit profile'],
    (360, 3.0): [_devBanner, 'Edit profile', 'Edit profile'],
    (375, 3.0): [_devBanner, 'Edit profile', 'Edit profile'],
    (390, 3.0): [_devBanner, 'Edit profile', 'Edit profile'],
    (430, 3.0): [_devBanner, 'Edit profile', 'Edit profile'],
  },
  'Operations': {
    (320, 3.0): [_devBanner],
    (360, 3.0): [_devBanner],
    (375, 3.0): [_devBanner],
    (390, 3.0): [_devBanner],
    (430, 3.0): [_devBanner],
  },
  'Settings': {
    (320, 3.0): [_devBanner, ..._settingsLinksCut],
    (360, 2.0): _settingsLinksCut,
    (360, 3.0): [_devBanner, ..._settingsLinksCut],
    (375, 3.0): [_devBanner, ..._settingsLinksCut],
    (390, 3.0): [_devBanner, ..._settingsLinksCut],
    (430, 2.0): _settingsLinksCut,
    (430, 3.0): [_devBanner, ..._settingsLinksCut],
  },
  'Metrics': {
    (320, 3.0): [_devBanner],
    (360, 3.0): [_devBanner],
    (375, 3.0): [_devBanner],
    (390, 3.0): [_devBanner],
    (430, 3.0): [_devBanner],
  },
};

/// The M24 pins and the M25 ones, as one table.
final _overflowPins = <String, Map<(int, double), int>>{
  for (final site in {..._knownOverflows.keys, ..._knownOverflowsM25.keys})
    site: {...?_knownOverflows[site], ...?_knownOverflowsM25[site]},
};

List<String>? _cutPin(String tool, int w, double s) =>
    _knownCut[tool]?[(w, s)] ?? _knownCutM25[tool]?[(w, s)];

/// The text cut off under [surface] ([expectNoTextClipped]'s measure: not
/// icons, not an AppBar's toolbar or tab bar), sorted; and how many texts
/// were measured.
(List<String>, int) _cutTexts(WidgetTester t, Finder surface) {
  final cut = <String>[];
  var measured = 0;
  for (final e in find
      .descendant(of: surface, matching: find.byType(RichText))
      .evaluate()) {
    final p = e.renderObject! as RenderParagraph;
    if (!p.hasSize || p.size.isEmpty) continue;
    if ((p.text.style?.fontFamily ?? '').contains('Icons')) continue;
    if (inAppBarToolbar(e)) continue;
    measured++;
    final need = p.getMaxIntrinsicHeight(p.size.width + 0.5);
    if (need - p.size.height > 0.5) cut.add(p.text.toPlainText());
  }
  return (cut..sort(), measured);
}

/// No text under [surface] rendered smaller than its size × [scale]: as
/// `expectTextNotShrunk`, except that a FittedBox is allowed when it does
/// NOT engage (its child fits it, so nothing is scaled). Observability's
/// figure tiles keep one as a stated backstop ("it does not engage
/// normally", observability_screen.dart `_kpiTile`); the shared helper fails
/// on its mere presence. One that does scale its child down fails here.
///
/// M25 · X4-R3: that allowance is Observability's only, one FittedBox per
/// figure tile ([_fittedBoxes]). Anywhere else a FittedBox fails on its mere
/// presence, as the shared helper: one that does not engage in the test font
/// can still shrink the text on a device whose font measures wider.
void _expectNotShrunk(
    WidgetTester t, Finder surface, double scale, String tool) {
  final fitted = find.descendant(of: surface, matching: find.byType(FittedBox));
  expect(fitted, findsNWidgets(_fittedBoxes[tool] ?? 0),
      reason: '$tool: a FittedBox where none is recorded (only '
          "Observability's figure tiles keep one, as a stated backstop)");
  for (final e in fitted.evaluate()) {
    final box = e.renderObject! as RenderFittedBox;
    final child = box.child!;
    expect(
        child.size.width <= box.size.width + 0.5 &&
            child.size.height <= box.size.height + 0.5,
        isTrue,
        reason: 'a FittedBox scales its text down: ${child.size} into '
            '${box.size}');
  }
  var checked = 0;
  for (final e in find
      .descendant(of: surface, matching: find.byType(RichText))
      .evaluate()) {
    final p = e.renderObject! as RenderParagraph;
    if ((p.text.style?.fontFamily ?? '').contains('Icons')) continue;
    var exempt = false;
    e.visitAncestorElements((a) {
      if (a.widget is CircleAvatar) exempt = true;
      return !exempt;
    });
    if (exempt || inAppBarToolbar(e)) continue;
    expect(p.textScaler.scale(10), closeTo(10 * scale, 0.01),
        reason: '"${p.text.toPlainText()}" was shrunk');
    checked++;
  }
  expect(checked, greaterThan(0), reason: 'premise: some text was measured');
}

/// The recorded site [report] is about, or null (not a Row, or not found).
String? _siteOf(WidgetTester t, String report, String tool) {
  final id = RegExp(
          r'The specific RenderFlex in question is:\s*(RenderFlex#[0-9a-f]+)')
      .firstMatch(report)
      ?.group(1);
  if (id == null) return null;
  for (final e in find.bySubtype<Flex>(skipOffstage: false).evaluate()) {
    if (describeIdentity(e.renderObject) != id) continue;
    // A Column too tall is never a recorded site, whatever it holds.
    if ((e.renderObject! as RenderFlex).direction != Axis.horizontal) {
      return null;
    }
    var label = '(no text)';
    for (final x in find
        .descendant(
            of: find.byElementPredicate((x) => x == e),
            matching: find.byType(Text),
            skipOffstage: false)
        .evaluate()) {
      final w = x.widget as Text;
      final s = (w.data ?? w.textSpan?.toPlainText() ?? '').trim();
      if (s.isEmpty) continue;
      label = s.length > 32 ? '${s.substring(0, 32)}…' : s;
      break;
    }
    return '$tool · Row "$label"';
  }
  return null;
}

void _expectFits(WidgetTester t, List<String> seen, Finder surface, String tool,
    int w, double s) {
  // Measured before any expect, so every finding is printed even when one
  // fails (the register is built from these lines).
  final (cut, measured) = _cutTexts(t, surface);
  for (final c in cut) {
    // ignore: avoid_print
    print('M24-X4-CUT $tool|$w|$s|$c');
  }
  final unexpected = <String>[];
  final counted = <String, int>{};
  for (final r in overflowsIn(t, seen, surface)) {
    final site = _siteOf(t, r, tool);
    final known =
        site != null && (_overflowPins[site]?.containsKey((w, s)) ?? false);
    // Where the Row is made (for the register; never matched on: lines move).
    final made =
        RegExp(r'error-causing widget was:[\s\S]*?([a-z_0-9]+\.dart:\d+)')
            .firstMatch(r)
            ?.group(1);
    // ignore: avoid_print
    print('M24-X4-OVERFLOW ${site ?? 'unrecorded site'} at $w dp ${s}x '
        '${known ? 'known' : 'NEW'} (${made ?? '?'})');
    if (known) {
      counted[site] = (counted[site] ?? 0) + 1;
      continue;
    }
    unexpected.add('[${site ?? 'unrecorded site'}] '
        '${r.split('\n').take(3).join(' ')}');
  }
  expect(unexpected, isEmpty, reason: 'a row overflowed');
  // Fewer is usually harmless (a Flutter or font change made a row that
  // overflowed by a few px fit): lower THAT cell, and its register row. More
  // is a new overflow. Neither is a reason to raise counts wholesale.
  for (final MapEntry(key: site, value: cells) in _overflowPins.entries) {
    if (!site.startsWith('$tool · ') || !cells.containsKey((w, s))) continue;
    final got = counted[site] ?? 0;
    final want = cells[(w, s)]!;
    expect(got, want,
        reason: got < want
            ? '$site at $w dp ${s}x: fewer than recorded: the record is out '
                'of date — update the pin and the register'
            : '$site at $w dp ${s}x: more than recorded: new overflow');
  }
  for (final MapEntry(key: site, value: n) in counted.entries) {
    // ignore: avoid_print
    print('M24-X4-CELL $tool|$w|$s|$site|$n');
  }
  _expectNotShrunk(t, surface, s, tool);
  expect(measured, greaterThan(0), reason: 'premise: some text was measured');
  final wantCut = _cutPin(tool, w, s) ?? const <String>[];
  expect(cut, wantCut,
      reason: cut.length > wantCut.length
          ? '$tool at $w dp ${s}x: text cut off by a fixed-size box that is '
              'not recorded: new'
          : cut.length < wantCut.length
              ? '$tool at $w dp ${s}x: fewer cut texts than recorded: the '
                  'record is out of date — update the pin and the register'
              : '$tool at $w dp ${s}x: a different text is cut off than the '
                  'one recorded');
}

/// RECORDED, NOT FIXED: QA Center's module tiles are ExpansionTiles inside a
/// coloured Container, so in a debug build each tile's ListTile reports
/// "ListTile background color or ink splashes may be invisible" every time
/// it is built (Flutter's debug check, list_tile.dart).
///
/// M25 · X4-R2: what is pinned is the STRUCTURE, not the number of builds.
/// This was `2 * allSuites().length` reports (the screen was built twice on
/// open), which counted builds: one more setState, or a Flutter or Riverpod
/// change, failed it as "new" with no new tile hidden. Now: the ListTiles
/// with a coloured box between them and their Material — Flutter's own test
/// ([_hiddenInkTiles]) — are one per module on QA Center and none on any
/// other tool; and the reports are some whole number of rounds of exactly
/// those tiles (none where there are none).
int _hiddenInkTilesExpected(String tool) =>
    tool == 'QA Center' ? allSuites().length : 0;

/// The ListTiles under [surface] whose ink a coloured box hides: between the
/// tile and its nearest Material, a ColoredBox or a DecoratedBox whose
/// decoration has a colour that is not fully transparent (list_tile.dart
/// `_findIntermediateWidget`, Flutter 3.44).
int _hiddenInkTiles(WidgetTester t, Finder surface) {
  var n = 0;
  for (final e in find
      .descendant(
          of: surface, matching: find.byType(ListTile), skipOffstage: false)
      .evaluate()) {
    var hidden = false;
    e.visitAncestorElements((a) {
      final w = a.widget;
      if (w is Material) return false;
      final c = switch (w) {
        ColoredBox(:final color) => color,
        DecoratedBox(decoration: BoxDecoration(:final color)) => color,
        DecoratedBox(decoration: ShapeDecoration(:final color)) => color,
        _ => null,
      };
      if (c != null && c.a > 0) {
        hidden = true;
        return false;
      }
      return true;
    });
    if (hidden) n++;
  }
  return n;
}

/// M26 · W5 · M25-TIA-04: whether a ListTile element's ink is hidden (the
/// same test as [_hiddenInkTiles], for one element) and Flutter's debug check
/// runs for it (list_tile.dart, Flutter 3.44: it has `onTap` or
/// `onLongPress`, or a tile colour, selected or not, that is not fully
/// transparent; the default is transparent). The themes read here are the
/// ones the tile's own build reads.
bool _reportsHiddenInk(Element e) {
  final tile = e.widget;
  if (tile is! ListTile) return false;
  final tileTheme = ListTileTheme.of(e);
  final theme = Theme.of(e).listTileTheme;
  final colours = [
    tile.tileColor ?? tileTheme.tileColor ?? theme.tileColor,
    tile.selectedTileColor ??
        tileTheme.selectedTileColor ??
        theme.selectedTileColor,
  ];
  if (tile.onTap == null &&
      tile.onLongPress == null &&
      !colours.any((c) => c != null && c.a > 0)) {
    return false;
  }
  var hidden = false;
  e.visitAncestorElements((a) {
    final w = a.widget;
    if (w is Material) return false;
    final c = switch (w) {
      ColoredBox(:final color) => color,
      DecoratedBox(decoration: BoxDecoration(:final color)) => color,
      DecoratedBox(decoration: ShapeDecoration(:final color)) => color,
      _ => null,
    };
    if (c != null && c.a > 0) {
      hidden = true;
      return false;
    }
    return true;
  });
  return hidden;
}

/// RECORDED, NOT FIXED (M25 · X4-R3): the FittedBoxes a tool may hold, none
/// of which may engage — Observability's figure tiles, one each.
const _fittedBoxes = <String, int>{'Observability': _observabilityTiles};

/// Observability's figure tiles (M25 · W8 probe: 12 on every phone and
/// scale).
const _observabilityTiles = 12;

/// RECORDED, NOT FIXED (M25 · X4-R7): the failures a tool records while it is
/// pumped with every read answered, by origin. None today: a section whose
/// read stops being answered records one, renders its failure state, and is
/// then fit-tested in place of its populated state — so it fails here.
const _knownFailures = <String, List<String>>{};

/// M25 · W8 · BACKLOG_ADD#26: what `generate_workout` answers when the MIE
/// debugger's "Generate & trace" is tapped (long operator text, as above).
Map<String, Object?> _trace() => {
      'trace_id': 'a1b2c3d4-0000-4000-8000-000000000001',
      'volume_factor': 0.85,
      'rules_triggered': [
        'deload_after_three_missed_sessions_in_a_row',
        'recovery_below_80_reduces_volume',
      ],
      'trace': [
        {
          'name': _longName,
          'decision': 'accepted',
          'score': 91.4,
          'reason': 'Matches the hypertrophy goal, uses the landmine that is '
              'available, and loads the hips and shoulders together.',
        },
        {
          'name': 'Barbell Back Squat',
          'decision': 'rejected',
          'score': 64.0,
          'rule': 'RECOVERY_LOW_SPINAL_LOAD',
          'reason': 'Recovery is 75%: heavy spinal loading is held back until '
              'it recovers.',
        },
      ],
      'warmup': [
        {'name': 'Half-Kneeling Landmine Press', 'type': 'REGRESSION'},
      ],
    };

void main() {
  late _Server server;
  // M25 · X4-R7: every failure the screens record (reportError), in order.
  // It was `setFailureSink((_) {})`, which discarded them.
  final failures = <AppFailure>[];
  // M26 · W5 · M25-TIA-04: the builds, since [open] began, of ListTiles that
  // run the hidden-ink debug check and fail it ([_reportsHiddenInk]).
  var inkTileBuilds = 0;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    _populate(server);
    failures.clear();
    setFailureSink(failures.add);
  });
  tearDown(resetFailureSink);

  /// Pumps [screen] for a signed-in admin whose role is confirmed, on a [w] dp
  /// phone at [s]x text, and checks [premises]. Returns the overflow reports
  /// and, kept apart from them, QA Center's ListTile debug reports.
  Future<(List<String>, List<String>)> open(WidgetTester t, Widget screen,
      List<String> premises, int w, double s) async {
    final seen = recordOverflows();
    // M25 · #26: at 3x QA Center is taller than 40000 px on a narrow phone,
    // so its last section (the log, "No runs yet") was never built; 3x gets
    // twice the height. Every 1x-2x cell keeps the window it had.
    fitWindow(t, w, s >= 3 ? 80000 : 40000, s);
    // After fitWindow: overflow reports still reach [seen].
    final listTileNotes = <String>[];
    final forward = FlutterError.onError;
    FlutterError.onError = (d) {
      if (d.toString().contains('ListTile background color or ink '
          'splashes may be invisible')) {
        listTileNotes.add(d.toString());
      } else {
        forward?.call(d);
      }
    };
    addTearDown(() => FlutterError.onError = forward);
    // M26 · W5 · M25-TIA-04: each build of such a tile, counted as it starts
    // (Element.rebuild calls this before the build), so the reports can be
    // pinned to exactly one per build, not to a whole multiple.
    inkTileBuilds = 0;
    final onRebuild = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (e, builtOnce) {
      onRebuild?.call(e, builtOnce);
      if (_reportsHiddenInk(e)) inkTileBuilds++;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = onRebuild);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'admin'}),
        ..._admin,
      ],
      child: MaterialApp(home: screen),
    ));
    for (var i = 0; i < 12; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    for (final p in premises) {
      expect(find.textContaining(p), findsWidgets,
          reason: 'premise: "$p" is shown (an admin whose role is '
              'confirmed, every area populated)');
    }
    return (seen, listTileNotes);
  }

  /// M25 · X4-R7: the failures recorded while [tool] was pumped, by origin,
  /// are the recorded ones ([_knownFailures]: none).
  void expectFailures(String tool, int w, double s) {
    final got = [for (final f in failures) f.origin];
    for (final o in got) {
      // ignore: avoid_print
      print('M25-W8-FAIL $tool|$w|$s|$o');
    }
    expect(got, _knownFailures[tool] ?? const <String>[],
        reason: '$tool at $w dp ${s}x: a read failed while the tool was '
            'pumped, so a section was measured in its failure state instead '
            'of populated; answer it in _populate.\n  ${failures.join('\n  ')}');
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  test('M25 pins add cells, never change one', () {
    for (final MapEntry(key: site, value: cells)
        in _knownOverflowsM25.entries) {
      for (final cell in cells.keys) {
        expect(_knownOverflows[site]?.containsKey(cell) ?? false, isFalse,
            reason: '$site $cell is an M24 pin');
      }
    }
    for (final MapEntry(key: tool, value: cells) in _knownCutM25.entries) {
      for (final cell in cells.keys) {
        expect(_knownCut[tool]?.containsKey(cell) ?? false, isFalse,
            reason: '$tool $cell is an M24 pin');
      }
    }
    expect(_knownOverflowsM25, isNotEmpty);
  });

  for (final MapEntry(key: tool, value: (screen, premises))
      in _screens.entries) {
    group(tool, () {
      for (final w in _phones) {
        for (final s in _scales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk or cut off',
              (t) async {
            final (seen, listTileNotes) =
                await open(t, screen, premises, w, s);
            final surface = find.byWidget(screen);
            final ink = _hiddenInkTiles(t, surface);
            // ignore: avoid_print
            print('M25-W8-INK $tool|$w|$s|$ink|${listTileNotes.length}');
            // ignore: avoid_print
            print('M25-W8-FITTED $tool|$w|$s|'
                '${find.descendant(of: surface, matching: find.byType(FittedBox)).evaluate().length}');
            expectFailures(tool, w, s);
            _expectFits(t, seen, surface, tool, w, s);
            // X4-R2: the structure, then whole rounds of reports from it.
            final wantInk = _hiddenInkTilesExpected(tool);
            expect(ink, wantInk,
                reason: ink > wantInk
                    ? '$tool: more ListTiles with hidden ink than recorded: '
                        'new'
                    : '$tool: fewer ListTiles with hidden ink than recorded: '
                        'the record is out of date');
            if (wantInk == 0) {
              expect(listTileNotes, isEmpty,
                  reason: '$tool: ListTile debug reports where no tile is '
                      'recorded: new');
            } else {
              expect(listTileNotes, isNotEmpty,
                  reason: 'premise: the debug check ran (a debug build)');
              expect(listTileNotes.length % wantInk, 0,
                  reason: '$tool: ${listTileNotes.length} ListTile debug '
                      'reports are not whole rounds of the $wantInk recorded '
                      'tiles: another ListTile reports');
              // M26 · W5 · M25-TIA-04: and exactly one per build of those
              // tiles: another source reporting a whole multiple of
              // $wantInk times passed the line above.
              expect(listTileNotes.length, inkTileBuilds,
                  reason: '$tool: ${listTileNotes.length} ListTile debug '
                      'reports for $inkTileBuilds builds of the tiles whose '
                      'ink is hidden: another ListTile reports');
            }
            await close(t);
          });
        }
      }
    });
  }

  // M25 · W8 · BACKLOG_ADD#26: states reached only by acting, on the same
  // matrix. Only what the action ADDS is measured for overflow (the reports
  // before it are the base test's); text shrunk or cut is measured on the
  // surface the action shows.
  group('after an action', () {
    for (final w in _phones) {
      for (final s in _scales) {
        testWidgets('QA Center, a module expanded: $w dp at ${s}x',
            (t) async {
          const tool = 'QA Center (module open)';
          final (seen, notes) = await open(
              t, const QaCenterScreen(), _screens['QA Center']!.$2, w, s);
          final tile = find.byType(ExpansionTile).first;
          seen.clear();
          final notesBefore = notes.length;
          await t.tap(find.descendant(of: tile, matching: find.byType(ListTile)));
          for (var i = 0; i < 12; i++) {
            await t.pump(const Duration(milliseconds: 50));
          }
          expect(find.descendant(of: tile, matching: find.text('Run this module')),
              findsOneWidget,
              reason: 'premise: the module is open');
          // M25 · FIX4 · REVIEW_W8 F3: the ListTile hidden-ink reports this
          // group captured and dropped are asserted, as the base test's are
          // (X4-R2: the structure, not the number of builds). Opening a
          // module hides no new tile's ink: QA Center still holds its
          // recorded tiles, the open module one of them (its header), and
          // what the action adds is that tile reporting again.
          expect(_hiddenInkTiles(t, find.byType(QaCenterScreen)),
              _hiddenInkTilesExpected('QA Center'),
              reason: '$tool: a ListTile whose ink is hidden appeared, or one '
                  'went: the record is out of date');
          expect(_hiddenInkTiles(t, tile), 1,
              reason: '$tool: the open module holds its header, and no other '
                  'tile with hidden ink');
          expect(notes.length, greaterThan(notesBefore),
              reason: 'premise: the debug check ran for the open module');
          expectFailures(tool, w, s);
          _expectFits(t, seen, tile, tool, w, s);
          await close(t);
        });

        testWidgets("the MIE debugger's trace: $w dp at ${s}x", (t) async {
          const tool = 'MIE Debugger (trace)';
          server.rpcAnswers['generate_workout'] = _trace();
          final (seen, notes) = await open(
              t, const MieDebuggerScreen(), _screens['MIE Debugger']!.$2, w, s);
          seen.clear();
          await t.tap(find.text('Generate & trace'));
          for (var i = 0; i < 12; i++) {
            await t.pump(const Duration(milliseconds: 50));
          }
          for (final p in [
            'DECISION TRACE',
            'CANDIDATES CONSIDERED',
            'RECOVERY_LOW_SPINAL_LOAD',
            'WARM-UP',
          ]) {
            expect(find.textContaining(p), findsWidgets,
                reason: 'premise: the trace is shown ("$p")');
          }
          // M25 · FIX4 · REVIEW_W8 F3: no tile with hidden ink, and no report.
          expect(_hiddenInkTiles(t, find.byType(MieDebuggerScreen)), 0,
              reason: '$tool: a ListTile whose ink is hidden: new');
          expect(notes, isEmpty,
              reason: '$tool: ListTile debug reports where no tile is '
                  'recorded: new');
          expectFailures(tool, w, s);
          _expectFits(t, seen, find.byType(MieDebuggerScreen), tool, w, s);
          await close(t);
        });

        testWidgets("People's Edit profile dialog: $w dp at ${s}x",
            (t) async {
          const tool = 'People (Edit profile)';
          final (seen, notes) = await open(
              t, const AdminPeopleScreen(), _screens['People']!.$2, w, s);
          seen.clear();
          await t.tap(find.text('Edit profile').first);
          for (var i = 0; i < 12; i++) {
            await t.pump(const Duration(milliseconds: 50));
          }
          final dialog = find.byType(AlertDialog);
          expect(dialog, findsOneWidget, reason: 'premise: the dialog is open');
          expect(find.descendant(of: dialog, matching: find.byType(TextField)),
              findsNWidgets(2),
              reason: 'premise: the first and last name');
          // M25 · FIX4 · REVIEW_W8 F3: no tile with hidden ink, on the
          // screen or in the dialog over it, and no report.
          expect(_hiddenInkTiles(t, find.byType(AdminPeopleScreen)), 0,
              reason: '$tool: a ListTile whose ink is hidden: new');
          expect(_hiddenInkTiles(t, dialog), 0,
              reason: '$tool: a ListTile whose ink is hidden: new');
          expect(notes, isEmpty,
              reason: '$tool: ListTile debug reports where no tile is '
                  'recorded: new');
          expectFailures(tool, w, s);
          _expectFits(t, seen, dialog, tool, w, s);
          await close(t);
        });
      }
    }
  });
}
