import 'dart:io';

import 'package:circle_fitness/features/admin/domain/admin_metrics.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/domain/admin_trust.dart';
import 'package:circle_fitness/features/admin/presentation/admin_attention_queue.dart';
import 'package:circle_fitness/features/admin/presentation/admin_ecosystem_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_metrics_panel.dart';
import 'package:circle_fitness/features/admin/presentation/admin_trust_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 18 · AW-11 · the admin console shows an instant on the operator's own
// calendar and clock.
//
// Four sites formatted a UTC DateTime (the parsers keep "…Z" as UTC) with
// toIso8601String and cut the zone marker off, so the date or time shown was
// UTC's with no zone named:
//  * admin_attention_queue.dart — an incident's date;
//  * admin_ecosystem_screen.dart — a content report's date;
//  * admin_metrics_panel.dart — the audit tail's HH:MM;
//  * admin_trust_screen.dart — the audit/security row's "YYYY-MM-DD HH:MM:SS".
// For an operator in New York, an incident raised at 22:10 on 6 December was
// listed as 7 December, and the audit row said 03:10. The repo's rule for the
// admin's day is the local one (admin_metrics.dart, C-APP-10). Each site now
// calls .toLocal() before formatting.
//
// The expected strings are computed from the instant with .toLocal(), so the
// positive checks are exact in any zone. The "not the UTC value" checks can
// only discriminate where the local value differs from UTC's (host
// America/Jamaica, TZ=America/New_York): elsewhere (UTC in CI) they are not
// asserted, and the premise test says so (review_final FT-1). The source guard
// at the end checks the four sites in any zone.
// MOCKED. HOW TO SEE IT FAIL: the four files from
// cplus-run/mission18/before_copies/sweepAW/ (failfirst/m18_aw11_*.log).

const _instant = '2026-12-07T03:10:00Z';
final _local = DateTime.utc(2026, 12, 7, 3, 10).toLocal();
String _two(int n) => n.toString().padLeft(2, '0');
final _localDate = '${_local.year}-${_two(_local.month)}-${_two(_local.day)}';
final _localTime = '${_two(_local.hour)}:${_two(_local.minute)}';
final _dateDiffers = _localDate != '2026-12-07';

String _allText(WidgetTester t) =>
    t.widgetList<Text>(find.byType(Text)).map((w) => w.data ?? '').join(' | ');

Future<void> _tall(WidgetTester t, List<Override> o, Widget home) async {
  await t.binding.setSurfaceSize(const Size(500, 4000));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t
      .pumpWidget(ProviderScope(overrides: o, child: MaterialApp(home: home)));
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

AdminAuditEvent _audit() => AdminAuditEvent.fromRow(const {
      'id': 'a1',
      'actor_id': '00000000-0000-4000-8000-0000000000aa',
      'subject_pseudonym': '11111111-1111-4111-8111-1111111111bb',
      'action': 'user_profiles.name.set',
      'occurred_at': _instant,
      'outcome': 'success',
      'category': 'admin_action',
    });

void main() {
  test('premise: the local date of the instant is not UTC\'s', () {
    if (_local.day == 6) return;
    if (Platform.environment['TZ'] == 'America/New_York') {
      fail('TZ=America/New_York was asked for but not honoured');
    }
    markTestSkipped('the local date of $_instant is UTC\'s in this zone '
        '(${_local.timeZoneName}): the "not the UTC value" checks are not '
        'asserted here; the source guard still runs');
  });

  testWidgets('attention queue: an incident is dated on the local calendar',
      (t) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        adminIncidentsProvider.overrideWith((_) async => [
              AdminIncident.fromRow(const {
                'id': 'i1',
                'summary': 'Failed sign-ins on one account',
                'occurred_at': _instant,
                'scope': 'Security',
                'severity': 'Critical',
              }),
            ]),
      ],
      child: const MaterialApp(
          home: Scaffold(
              body: SingleChildScrollView(child: AdminAttentionQueue()))),
    ));
    await t.pump();
    final text = _allText(t);
    expect(text, contains('Security · $_localDate'));
    if (_dateDiffers) {
      expect(text, isNot(contains('2026-12-07')),
          reason: 'THE defect: the UTC date, with no zone named');
    }
  });

  testWidgets('ecosystem: a content report is dated on the local calendar',
      (t) async {
    await _tall(
        t,
        [
          currentUserProvider.overrideWithValue(null),
          adminCommunityOverviewProvider.overrideWith((_) async => null),
          adminEventsOverviewProvider.overrideWith((_) async => null),
          adminTrainingOverviewProvider.overrideWith((_) async => null),
          adminRevenueOverviewProvider.overrideWith((_) async => null),
          adminWearableConnectionsProvider.overrideWith((_) async => null),
          adminCanModerateProvider.overrideWith((_) async => false),
          adminCanCreateEventsProvider.overrideWith((_) async => false),
          adminEventDirectoryProvider.overrideWith((_) async => null),
          adminCanUpdateEventsProvider.overrideWith((_) async => false),
          adminOpenReportsProvider.overrideWith((_) async => [
                AdminContentReport.fromRow(const {
                  'id': 'r1',
                  'target_type': 'post',
                  'target_id': 'p1',
                  'reason': 'this is harassment',
                  'created_at': _instant,
                }),
              ]),
        ],
        const AdminEcosystemScreen());
    final text = _allText(t);
    expect(text, contains(_localDate));
    if (_dateDiffers) {
      expect(text, isNot(contains('2026-12-07')),
          reason: 'THE defect: the UTC date, with no zone named');
    }
  });

  testWidgets('metrics panel: the audit tail shows the local time of day',
      (t) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        adminActivityOverviewProvider.overrideWith((_) async => null),
        adminUserOverviewProvider.overrideWith((_) async => null),
        adminEventsOverviewProvider.overrideWith((_) async => null),
        adminCommunityOverviewProvider.overrideWith((_) async => null),
        adminRevenueOverviewProvider.overrideWith((_) async => null),
        adminReleaseStatusProvider.overrideWith((_) async => null),
        adminIncidentsProvider.overrideWith((_) async => null),
        adminAuditEventsProvider.overrideWith((_) async => [_audit()]),
      ],
      child: const Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: MediaQueryData(size: Size(420, 900)),
          child: SizedBox(
            width: 420,
            height: 900,
            child: SingleChildScrollView(child: AdminMetricsPanel()),
          ),
        ),
      ),
    ));
    await t.pump();
    final text = _allText(t);
    expect(text, contains(_localTime));
    if (_localTime != '03:10') {
      expect(text, isNot(contains('03:10')),
          reason: 'THE defect: the UTC clock, with no zone named');
    }
  });

  testWidgets('trust: an audit row shows the local date and time', (t) async {
    await _tall(
        t,
        [
          adminGuardianStateProvider.overrideWith((_) async => null),
          adminCanViewGuardianProvider.overrideWith((_) async => false),
          adminGovernancePoliciesProvider.overrideWith((_) async => null),
          adminSecurityEventsProvider.overrideWith((_) async => null),
          adminIncidentsProvider.overrideWith((_) async => null),
          adminAuditEventsProvider.overrideWith((_) async => [_audit()]),
          adminCanUpdateIncidentsProvider.overrideWith((_) async => false),
          adminCanManageGuardianProvider.overrideWith((_) async => false),
        ],
        const AdminTrustScreen());
    final text = _allText(t);
    expect(text, contains('$_localDate $_localTime:00'));
    if (_dateDiffers || _localTime != '03:10') {
      expect(text, isNot(contains('2026-12-07 03:10')),
          reason: 'THE defect: the UTC date and clock, with no zone named');
    }
  });

  test('source guard: the four sites call .toLocal() before formatting', () {
    String code(String f) => File('lib/features/admin/presentation/$f')
        .readAsLinesSync()
        .map((l) => l.split('//').first)
        .join('\n');
    final sites = {
      'admin_attention_queue.dart':
          RegExp(r'occurredAt!\s*\.toLocal\(\)\s*\.toIso8601String\(\)'),
      'admin_ecosystem_screen.dart': RegExp(
          r'report\.createdAt\?\s*\.toLocal\(\)\s*\.toIso8601String\(\)'),
      'admin_metrics_panel.dart': RegExp(
          r'at\s*\.toLocal\(\)\s*\.toIso8601String\(\)\s*\.split\(.T.\)\s*\.last'),
      'admin_trust_screen.dart': RegExp(
          r'event\.occurredAt\?\s*\.toLocal\(\)\s*\.toIso8601String\(\)'),
    };
    final unlocal = {
      'admin_attention_queue.dart': RegExp(r'occurredAt!\s*\.toIso8601String'),
      'admin_ecosystem_screen.dart':
          RegExp(r'report\.createdAt\?\s*\.toIso8601String'),
      'admin_metrics_panel.dart':
          RegExp(r'\bat\s*\.toIso8601String\(\)\s*\.split\(.T.\)\s*\.last'),
      'admin_trust_screen.dart':
          RegExp(r'event\.occurredAt\?\s*\.toIso8601String'),
    };
    for (final f in sites.keys) {
      final src = code(f);
      expect(sites[f]!.hasMatch(src), isTrue, reason: '$f: .toLocal() missing');
      expect(unlocal[f]!.hasMatch(src), isFalse,
          reason: '$f: an instant formatted on the UTC calendar again');
    }
  });
}
