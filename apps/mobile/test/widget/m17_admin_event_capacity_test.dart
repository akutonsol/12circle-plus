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

// Mission 17 · RM-6b · the admin console's event capacity is read as the
// vendor's is (RM-6).
//
// admin_ecosystem_screen.dart read Capacity with `int.tryParse`:
//  * Create event sent a typo ("5O", "1,000", "50 people") as no capacity —
//    null is "no limit" — and "-5" as -5;
//  * Edit event compared the parsed value with the stored one, so a typo was
//    "unchanged": with nothing else edited the operator was told "Nothing was
//    changed, so nothing was saved."; with the title edited too, the title was
//    saved and the capacity edit dropped without a word.
// Now a capacity that cannot be read is said, in the number reader's words
// ('Check the capacity: "5O" is not a whole number.'), and nothing is created
// or saved. Blank is still "no limit" on Create and "leave alone" on Edit
// (165's null), as before.
//
// Harness: admin_ecosystem_screen_test's — the real screen, every provider it
// reads overridden; the service a fake that records what it was asked.
// MOCKED. HOW TO SEE IT FAIL: admin_ecosystem_screen.dart from
// cplus-run/mission17/before_copies/rm6b/ (failfirst/m17_rm6b_prefix.log).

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

  Future<void> pump(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      overrides: [
        adminMetricsServiceProvider.overrideWithValue(service),
        currentUserProvider.overrideWithValue(null),
        adminCommunityOverviewProvider.overrideWith((_) async => null),
        adminEventsOverviewProvider
            .overrideWith((_) async => AdminEventsOverview.fromRow(const {
                  'events_total': 3,
                  'event_registrations_total': 4,
                  'event_registrations_attended': 1,
                  'event_attendance_rate_pct': 25,
                  'event_registrations_30d': 2,
                })),
        adminTrainingOverviewProvider.overrideWith((_) async => null),
        adminRevenueOverviewProvider.overrideWith((_) async => null),
        adminWearableConnectionsProvider.overrideWith((_) async => null),
        adminOpenReportsProvider.overrideWith((_) async => null),
        adminCanModerateProvider.overrideWith((_) async => false),
        adminCanCreateEventsProvider.overrideWith((_) async => true),
        adminEventDirectoryProvider.overrideWith((_) async => [
              AdminEventRow.fromRow(const {
                'id': 'e1',
                'title': 'Autumn workshop',
                'status': 'upcoming',
                'event_date': '2027-01-09T09:00:00Z',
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

  Finder field(String label) => find.widgetWithText(TextField, label);

  Future<void> create(WidgetTester t, String capacity) async {
    await pump(t);
    await t.tap(find.text('Create event'));
    await t.pumpAndSettle();
    await t.enterText(field('Title'), 'Spring workshop');
    await t.enterText(field('Capacity'), capacity);
    await t.tap(find.text('Choose date'));
    await t.pumpAndSettle();
    await t.tap(find.text('OK'));
    await t.pumpAndSettle();
    await t.tap(find.text('Create'));
    await t.pumpAndSettle();
  }

  Future<void> edit(WidgetTester t, String capacity, {String? title}) async {
    await pump(t);
    await t.tap(find.text('Edit event'));
    await t.pumpAndSettle();
    expect(field('Capacity'), findsOneWidget, reason: 'premise');
    if (title != null) await t.enterText(field('Title'), title);
    await t.enterText(field('Capacity'), capacity);
    await t.tap(find.text('Save'));
    await t.pumpAndSettle();
  }

  group('Create event', () {
    for (final (typed, said) in [
      ('5O', 'Check the capacity: "5O" is not a whole number.'),
      ('1,000', 'Check the capacity: "1,000" is not a whole number.'),
      ('-5', 'Check the capacity: "-5" cannot be negative.'),
    ]) {
      testWidgets('"$typed" is refused and said; nothing is created',
          (t) async {
        await create(t, typed);
        expect(service.created, isEmpty,
            reason: 'THE defect: "$typed" was sent (a typo as no limit)');
        expect(find.textContaining(said), findsOneWidget);
        expect(find.textContaining('Nothing was created.'), findsOneWidget);
      });
    }

    testWidgets('control: "40" is sent as 40', (t) async {
      await create(t, '40');
      expect(service.created, [
        {'title': 'Spring workshop', 'max_capacity': 40}
      ]);
    });

    testWidgets('control: blank is no limit, as the field always was',
        (t) async {
      await create(t, '');
      expect(service.created, [
        {'title': 'Spring workshop', 'max_capacity': null}
      ]);
    });
  });

  group('Edit event (stored capacity 50)', () {
    testWidgets('"5O" is refused and said — not "nothing was changed"',
        (t) async {
      await edit(t, '5O');
      expect(service.updated, isEmpty);
      expect(find.textContaining('Nothing was changed'), findsNothing,
          reason: 'THE defect: a typo read as "unchanged"');
      expect(
          find.textContaining(
              'Check the capacity: "5O" is not a whole number.'),
          findsOneWidget);
      expect(find.textContaining('Nothing was saved.'), findsOneWidget);
    });

    testWidgets(
        'a new title with "5O": refused — not saved with the capacity edit '
        'dropped', (t) async {
      await edit(t, '5O', title: 'Autumn workshop (full day)');
      expect(service.updated, isEmpty,
          reason: 'THE defect: the title was saved and the capacity edit '
              'dropped without a word');
      expect(
          find.textContaining(
              'Check the capacity: "5O" is not a whole number.'),
          findsOneWidget);
    });

    testWidgets('control: "40" is saved as 40', (t) async {
      await edit(t, '40');
      expect(service.updated, [
        {'title': null, 'max_capacity': 40}
      ]);
    });

    testWidgets('control: "50" unchanged — "Nothing was changed", as before',
        (t) async {
      await edit(t, '50');
      expect(service.updated, isEmpty);
      expect(find.textContaining('Nothing was changed'), findsOneWidget);
    });
  });
}
