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

// Mission 21 · H-03 · Edit event's "Change date" dropped the event's time.
//
// The date picker returns a date at local midnight, and the dialog saved it
// as the event's new start. An event at 18:30 moved to another day started
// at 00:00, and re-picking the SAME day also wrote midnight (the picked value
// differs from the stored one), all without a word. Changing the date keeps
// the event's local time of day; re-picking its own day changes nothing.
//
// The harness is m18_admin_event_date_picker_bounds_test's: the real screen,
// every provider it reads overridden. MOCKED. Runs in any TZ (the suite runs
// in America/Jamaica, America/New_York and UTC): the event's start is built
// in local time and compared in local time.
// HOW TO SEE IT FAIL: admin_ecosystem_screen.dart from
// cplus-run/mission21/before_copies/fix4_H03/.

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

  // Next year, 9 January, 18:30 local: inside the picker's window, and a day
  // whose month view also shows the 12th.
  final start = DateTime(DateTime.now().year + 1, 1, 9, 18, 30);

  Future<void> openPicker(WidgetTester t) async {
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

  testWidgets('moving the event to another day keeps its time of day',
      (t) async {
    await openPicker(t);
    await pickDayAndSave(t, 12);

    expect(service.updated, hasLength(1), reason: 'premise: the date changed');
    final saved = service.updated.single!.toLocal();
    expect(DateTime(saved.year, saved.month, saved.day),
        DateTime(start.year, 1, 12),
        reason: 'premise: the picked day is saved');
    expect((saved.hour, saved.minute), (18, 30),
        reason: 'THE defect: the event now starts at local midnight');
  });

  testWidgets("re-picking the event's own day changes nothing", (t) async {
    await openPicker(t);
    await pickDayAndSave(t, 9);

    expect(service.updated, isEmpty,
        reason: 'THE defect: the same day was saved as a new (midnight) start');
    expect(find.text('Nothing was changed, so nothing was saved.'),
        findsOneWidget);
  });
}
