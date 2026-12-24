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

// M18 · review S12-9 (S11-5's sibling). Edit event's "Change date" opened
// its picker with the event's own date as the initial date but bounds that
// need not contain it: lastDate is 1 January of three years on, and before
// 2020 firstDate was 2020 itself. An event stored outside them (imported, or
// entered in SQL) made the picker assert, and the row did nothing. The bounds
// now reach the event's date; for any date inside them they are unchanged.
//
// The harness is m17_admin_event_capacity_test's: the real screen, every
// provider it reads overridden. MOCKED. HOW TO SEE IT FAIL: restore
// admin_ecosystem_screen.dart from
// cplus-run/mission18/before_copies/s12_review/.

class _Service extends AdminMetricsService {
  _Service() : super(client: SupabaseClient('http://127.0.0.1:1', 'test-key'));
  final created = <Map<String, Object?>>[];
  final updated = <Map<String, Object?>>[];

  @override
  Future<String?> createEvent({
    required String title,
    required DateTime eventDate,
    String? description,
    String? location,
    int? maxCapacity,
  }) async {
    created.add({'title': title, 'max_capacity': maxCapacity});
    return 'new-1';
  }

  @override
  Future<void> updateEvent({
    required String eventId,
    String? title,
    String? description,
    String? location,
    DateTime? eventDate,
    int? maxCapacity,
  }) async {
    updated.add({'title': title, 'max_capacity': maxCapacity});
  }
}

void main() {
  late _Service service;

  setUp(() {
    service = _Service();
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  Future<void> pump(WidgetTester t, String eventDate) async {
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
                'title': 'Autumn workshop',
                'status': 'upcoming',
                'event_date': eventDate,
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
  }

  Future<void> changeDate(WidgetTester t, String eventDate) async {
    await pump(t, eventDate);
    await t.tap(find.text('Edit event'));
    await t.pumpAndSettle();
    await t.tap(find.text('Change date'));
    await t.pumpAndSettle();
  }

  final farFuture = '${DateTime.now().year + 5}-06-01T09:00:00Z';

  for (final (name, date) in [
    ('dated past the three-year window', farFuture),
    ('dated before 2020', '2019-05-01T09:00:00Z'),
  ]) {
    testWidgets('an event $name opens its picker', (t) async {
      await changeDate(t, date);
      expect(t.takeException(), isNull,
          reason: 'S12-9: the picker asserted on its bounds');
      expect(find.byType(DatePickerDialog), findsOneWidget,
          reason: 'S12-9: "Change date" did nothing');
      await t.tap(find.text('Cancel').last); // the picker's, over the dialog's
      await t.pumpAndSettle();
    });
  }

  testWidgets('control: an event inside the window opens its picker',
      (t) async {
    await changeDate(t, '${DateTime.now().year + 1}-01-09T09:00:00Z');
    expect(t.takeException(), isNull);
    expect(find.byType(DatePickerDialog), findsOneWidget);
    await t.tap(find.text('Cancel').last); // the picker's, over the dialog's
    await t.pumpAndSettle();
  });
}
