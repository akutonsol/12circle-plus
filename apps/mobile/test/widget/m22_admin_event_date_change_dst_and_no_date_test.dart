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

// M22 · M21 fix-review follow-up (M21-3 / H-03): test hardening only, no
// code change. Edit event's "Change date" rebuilds the event's local time of
// day on the picked day (admin_ecosystem_screen.dart, M21 · H-03). Two cases
// the M21 test did not pin:
//
//  * Across a DST change: an 18:30 event moved from 1 March to 20 March stays
//    18:30 local (in America/New_York that is one hour earlier in UTC). This
//    pins the wall-clock rule against a switch to `Duration` arithmetic,
//    which would give 19:30 there. The suite runs in America/Jamaica,
//    America/New_York and UTC; the DST half bites in New York.
//  * An event with no recorded date: the picked day at local midnight, the
//    behaviour before M21 and unchanged by it.
//
// Harness: m21_admin_event_date_change_keeps_time_test's. MOCKED.
// Not fail-first: these pin existing (correct) behaviour. Verified by the
// round-2 review (cplus-run/mission22/reviews/FIX_REVIEW_ROUND2.md, item 2):
//  * the DST test kills a "move by whole 24-hour days" mutant in
//    America/New_York ONLY. In America/Jamaica and UTC there is no offset
//    change, so it passes there. CI runs in UTC (ci.yml, no TZ), so this
//    half is guarded only by the TZ=America/New_York suite run.
//  * `had.add(picked.difference(<had's local midnight>))` is NOT caught: the
//    offsets cancel, and it is wrong only when the change falls on the event's
//    own day or the picked day.
//  * the no-date test kills a "noon" or "now" default in every zone.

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

void main() {
  late _Service service;
  setUp(() {
    service = _Service();
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  Future<void> openPicker(WidgetTester t, DateTime? start) async {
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
                'event_date': start?.toUtc().toIso8601String(),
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

  testWidgets('across a DST change the event keeps its local wall-clock time',
      (t) async {
    // US clocks go forward on the second Sunday of March: always between
    // the 1st and the 20th.
    final start = DateTime(DateTime.now().year + 1, 3, 1, 18, 30);
    await openPicker(t, start);
    await pickDayAndSave(t, 20);
    expect(service.updated, hasLength(1), reason: 'premise: the date changed');
    final saved = service.updated.single!.toLocal();
    expect(DateTime(saved.year, saved.month, saved.day),
        DateTime(start.year, 3, 20));
    expect((saved.hour, saved.minute), (18, 30),
        reason: 'the local time of day is kept, not a 24-hour multiple');
    expect(service.updated.single!.toUtc(),
        DateTime(start.year, 3, 20, 18, 30).toUtc(),
        reason: 'the instant is 18:30 local on the new day, whatever the '
            "zone's offset on that day");
  });

  testWidgets('an event with no date gets the picked day at local midnight',
      (t) async {
    final now = DateTime.now();
    final day = now.day == 15 ? 16 : 15;
    await openPicker(t, null);
    await pickDayAndSave(t, day);
    expect(service.updated, hasLength(1), reason: 'premise: a date was set');
    final saved = service.updated.single!.toLocal();
    expect(saved, DateTime(now.year, now.month, day),
        reason: 'no time to keep: local midnight on the picked day, as before');
  });
}
