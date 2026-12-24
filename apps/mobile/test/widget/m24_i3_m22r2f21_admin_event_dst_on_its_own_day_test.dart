import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/data/admin_metrics_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_metrics.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_ecosystem_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/dst_premise.dart' show keepsUsClockChanges;

// Mission 24 · Item 3 · M22-R2-F2-1 (test only, from the M22 round-2 fix
// review, FIX_REVIEW_ROUND2.md item 2, finding F2-1).
//
// Edit event's "Change date" rebuilds the event's local time of day on the
// picked day (admin_ecosystem_screen.dart, M21 · H-03). The M22 DST test
// (m22_admin_event_date_change_dst_and_no_date_test.dart) moves an event
// from 1 to 20 March, so the clock change lies strictly BETWEEN the two days;
// there the offsets cancel, and the mutant E2
//   had.add(picked.difference(DateTime(had.year, had.month, had.day)))
// gives the right answer and survives. It is wrong only when the change
// falls on the event's own day or on the picked day — the cases here:
//
//  * an 18:30 event ON the spring-forward Sunday, moved to the 20th: that
//    day is 23 hours long, so E2 gives 17:30;
//  * an 18:30 event on 1 March moved ONTO the spring-forward Sunday: E2
//    gives 19:30;
//  * an 18:30 event ON the fall-back Sunday, moved to 20 November: that day
//    is 25 hours long, so E2 gives 19:30.
//
// Meaningful only in a zone with the US clock changes (R-36): the suite's
// America/New_York run. In America/Jamaica and UTC there is no change, so
// they pass on E2 too. Not skipped there; but a run that ASKED for a US zone
// and sees no change fails, because then the zone was not honoured.
//
// Not fail-first: this pins existing, correct behaviour. Its strength is
// shown by mutants (cplus-run/mission24/impl/I3_C/notes.md, M22-R2-F2-1).
//
// Harness: the M22 test's. MOCKED.

class _Service extends AdminMetricsService {
  _Service() : super(client: SupabaseClient('http://127.0.0.1:1', 'test-key'));
  final updated = <DateTime?>[];

  @override
  Future<void> updateEvent({
    required String eventId,
    String? title,
    String? description,
    String? location,
    DateTime? eventDate,
    int? maxCapacity,
  }) async {
    updated.add(eventDate);
  }
}

/// The [n]th Sunday of [month] in [year] (US changes: 2nd of March, 1st of
/// November).
int _nthSunday(int year, int month, int n) {
  final first = DateTime(year, month, 1);
  final firstSunday = 1 + (DateTime.sunday - first.weekday) % 7;
  return firstSunday + 7 * (n - 1);
}

/// Fails when the run asked for a US zone but this process sees no change on
/// [day]: then the dated checks below prove nothing.
void _zonePremise(DateTime day) {
  final next = DateTime(day.year, day.month, day.day + 1);
  final changes = next.difference(day) != const Duration(days: 1);
  final asked = Platform.environment['TZ'] ?? '';
  final tz = asked.startsWith(':') ? asked.substring(1) : asked;
  if (keepsUsClockChanges.contains(tz)) {
    expect(changes, isTrue,
        reason: 'TZ=$asked was asked for, but no clock change is seen on '
            '$day: the zone was not honoured');
  }
}

void main() {
  late _Service service;
  setUp(() {
    service = _Service();
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  Future<void> openPicker(WidgetTester t, DateTime start) async {
    await t.binding.setSurfaceSize(const Size(500, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      overrides: [
        adminMetricsServiceProvider.overrideWithValue(service),
        currentUserProvider.overrideWithValue(null),
        adminCommunityOverviewProvider.overrideWith((_) async => null),
        adminEventsOverviewProvider.overrideWith((_) async => null),
        adminTrainingOverviewProvider.overrideWith((_) async => null),
        adminRevenueOverviewProvider.overrideWith((_) async => null),
        adminWearableConnectionsProvider.overrideWith((_) async => null),
        adminOpenReportsProvider.overrideWith((_) async => null),
        adminCanModerateProvider.overrideWith((_) async => false),
        adminCanCreateEventsProvider.overrideWith((_) async => true),
        adminEventDirectoryProvider.overrideWith((_) async => [
              AdminEventRow.fromRow({
                'id': 'e1',
                'title': 'Evening workshop',
                'status': 'upcoming',
                'event_date': start.toUtc().toIso8601String(),
                'max_capacity': 50,
              }),
            ]),
        adminCanUpdateEventsProvider.overrideWith((_) async => true),
      ],
      child: const MaterialApp(home: AdminEcosystemScreen()),
    ));
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    await t.tap(find.text('Edit event'));
    await t.pumpAndSettle();
    await t.tap(find.text('Change date'));
    await t.pumpAndSettle();
    expect(find.byType(DatePickerDialog), findsOneWidget, reason: 'premise');
  }

  Future<void> pickDayAndSave(WidgetTester t, int day) async {
    await t.tap(find.descendant(
        of: find.byType(DatePickerDialog), matching: find.text('$day')));
    await t.pumpAndSettle();
    await t.tap(find.text('OK'));
    await t.pumpAndSettle();
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
  }

  void expectSavedAt(DateTime target) {
    expect(service.updated, hasLength(1), reason: 'premise: the date changed');
    final saved = service.updated.single!.toLocal();
    expect(DateTime(saved.year, saved.month, saved.day),
        DateTime(target.year, target.month, target.day));
    expect((saved.hour, saved.minute), (18, 30),
        reason: 'the local time of day is kept, even when the clock changes '
            'on the event\'s own day or on the picked day');
    expect(service.updated.single!.toUtc(), target.toUtc(),
        reason: 'the instant is 18:30 local on the new day');
  }

  final year = DateTime.now().year + 1;
  final springDay = _nthSunday(year, 3, 2);
  final fallDay = _nthSunday(year, 11, 1);

  testWidgets(
      'an event ON the spring-forward day, moved later, stays 18:30 '
      '(E2 would give 17:30)', (t) async {
    final start = DateTime(year, 3, springDay, 18, 30);
    _zonePremise(DateTime(year, 3, springDay));
    await openPicker(t, start);
    await pickDayAndSave(t, 20);
    expectSavedAt(DateTime(year, 3, 20, 18, 30));
  });

  testWidgets(
      'an event moved ONTO the spring-forward day stays 18:30 '
      '(E2 would give 19:30)', (t) async {
    final start = DateTime(year, 3, 1, 18, 30);
    _zonePremise(DateTime(year, 3, springDay));
    await openPicker(t, start);
    await pickDayAndSave(t, springDay);
    expectSavedAt(DateTime(year, 3, springDay, 18, 30));
  });

  testWidgets(
      'an event ON the fall-back day, moved later, stays 18:30 '
      '(E2 would give 19:30)', (t) async {
    final start = DateTime(year, 11, fallDay, 18, 30);
    _zonePremise(DateTime(year, 11, fallDay));
    await openPicker(t, start);
    await pickDayAndSave(t, 20);
    expectSavedAt(DateTime(year, 11, 20, 18, 30));
  });
}
