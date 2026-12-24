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

// Mission 18 · AW-10 · an event the operator creates appears in the Events
// directory on the same screen.
//
// admin_ecosystem_screen.dart's Create event invalidated only
// adminEventsOverviewProvider (the aggregate). The Events directory — the list
// the operator edits from, read by adminEventDirectoryProvider — was not
// re-read, so the event just created was missing from it until the screen was
// left and reopened. Edit event already re-reads the directory (line ~974);
// Create now does the same.
//
// Harness: m17_admin_event_capacity_test's — the real screen, every provider
// it reads overridden; the directory reads a list the fake service appends to.
// MOCKED. HOW TO SEE IT FAIL: admin_ecosystem_screen.dart from
// cplus-run/mission18/before_copies/sweepAW/ (failfirst/m18_aw10_*.log).

class _Service extends AdminMetricsService {
  _Service(this.rows)
      : super(client: SupabaseClient('http://127.0.0.1:1', 'test-key'));
  final List<Map<String, Object?>> rows;
  bool fail = false;

  @override
  Future<String?> createEvent({
    required String title,
    required DateTime eventDate,
    String? description,
    String? location,
    int? maxCapacity,
  }) async {
    if (fail) throw Exception('denied');
    rows.add({
      'id': 'new-1',
      'title': title,
      'status': 'upcoming',
      'event_date': eventDate.toUtc().toIso8601String(),
      'max_capacity': maxCapacity,
    });
    return 'new-1';
  }
}

void main() {
  late List<Map<String, Object?>> rows;
  late _Service service;
  late int directoryReads;

  setUp(() {
    rows = [
      {
        'id': 'e1',
        'title': 'Autumn workshop',
        'status': 'upcoming',
        'event_date': '2027-01-09T09:00:00Z',
        'max_capacity': 50,
      },
    ];
    service = _Service(rows);
    directoryReads = 0;
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  Future<void> pump(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      overrides: [
        adminMetricsServiceProvider.overrideWithValue(service),
        currentUserProvider.overrideWithValue(null),
        adminCommunityOverviewProvider.overrideWith((_) async => null),
        // The Create event action sits in the Events card, which is drawn
        // only when the overview is readable.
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
        adminOpenReportsProvider.overrideWith((_) async => null),
        adminCanModerateProvider.overrideWith((_) async => false),
        adminCanCreateEventsProvider.overrideWith((_) async => true),
        adminEventDirectoryProvider.overrideWith((_) async {
          directoryReads++;
          return [for (final r in rows) AdminEventRow.fromRow(r)];
        }),
        adminCanUpdateEventsProvider.overrideWith((_) async => true),
      ],
      child: const MaterialApp(home: AdminEcosystemScreen()),
    ));
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> create(WidgetTester t) async {
    await t.tap(find.text('Create event'));
    await t.pumpAndSettle();
    await t.enterText(
        find.widgetWithText(TextField, 'Title'), 'Spring workshop');
    await t.tap(find.text('Choose date'));
    await t.pumpAndSettle();
    await t.tap(find.text('OK'));
    await t.pumpAndSettle();
    await t.tap(find.text('Create'));
    await t.pumpAndSettle();
  }

  testWidgets('the event just created is listed in the Events directory',
      (t) async {
    await pump(t);
    expect(find.text('Autumn workshop'), findsWidgets, reason: 'premise');
    expect(find.text('Spring workshop'), findsNothing, reason: 'premise');
    final before = directoryReads;
    await create(t);
    expect(rows.length, 2, reason: 'premise: the create reached the service');
    expect(directoryReads, before + 1,
        reason: 'THE defect: the directory was not re-read after a create');
    expect(find.text('Spring workshop'), findsWidgets,
        reason: 'THE defect: the new event was missing from the list');
  });

  testWidgets('control: a create that fails does not re-read the directory',
      (t) async {
    await pump(t);
    service.fail = true;
    final before = directoryReads;
    await create(t);
    expect(directoryReads, before);
    expect(find.textContaining('The event was not created.'), findsOneWidget);
  });
}
