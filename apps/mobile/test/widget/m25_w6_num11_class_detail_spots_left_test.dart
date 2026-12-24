import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/classes/data/live_class_service.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/class_detail_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/row_checking_postgrest.dart';

// Mission 25 · W6 · NUM-11 (REVIEW_I4_NUMERIC §1): the class detail showed
// `spotsLeft` (capacity - booked) raw. A class booked past its capacity
// (before migration 188's capacity check, or an admin lowering the capacity
// afterwards) read "-2 left". It now reads "0 left": the existing format with
// the number floored at 0. The getter, and the class card (which only uses
// it when the class is not full), are unchanged.
//
// Harness: m18_class_book_failure_test's (the real screen in a GoRouter, the
// class through selectedClassProvider). MOCKED.
// HOW TO SEE IT FAIL: class_detail_screen.dart from
// cplus-run/mission25/impl/W6/before/ (logs/NUM-11_before.log).

const _uid = '00000000-0000-4000-8000-0000000b0011';

FitnessClass _class({required int capacity, required int booked}) =>
    FitnessClass(
      id: 'c1',
      title: 'Kettlebell Complexes',
      description: 'Full-body kettlebell complexes.',
      category: ClassCategory.strength,
      status: ClassStatus.upcoming,
      startTime: DateTime.now().add(const Duration(days: 2)),
      durationMinutes: 45,
      capacity: capacity,
      bookedCount: booked,
      waitlistCount: 0,
      instructor:
          ClassInstructor(id: 'i1', name: 'Nadia', role: 'coach', rating: 4.9),
      location: 'Studio 2',
      isVirtual: false,
      isBooked: false,
      isWaitlisted: false,
      tags: const [],
    );

void main() {
  late RowCheckingPostgrest server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> open(WidgetTester t, FitnessClass c) async {
    await t.binding.setSurfaceSize(const Size(420, 2400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final router = GoRouter(routes: [
      GoRoute(
          path: '/', builder: (_, __) => const Scaffold(body: Text('LIST'))),
      GoRoute(path: '/d', builder: (_, __) => const ClassDetailScreen()),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        selectedClassProvider.overrideWith((ref) => c),
        liveClassServiceProvider.overrideWithValue(LiveClassService()),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    router.push('/d');
    await t.pump();
    for (var i = 0; i < 8; i++) {
      await t.pump(const Duration(milliseconds: 250));
    }
  }

  testWidgets('THE defect: capacity 10, 12 booked — "0 left", never "-2 left"',
      (t) async {
    await open(t, _class(capacity: 10, booked: 12));
    expect(find.text('-2 left'), findsNothing,
        reason: 'NUM-11: a negative number of places');
    expect(find.text('0 left'), findsOneWidget);
  });

  testWidgets('control: exactly full is "0 left"', (t) async {
    await open(t, _class(capacity: 10, booked: 10));
    expect(find.text('0 left'), findsOneWidget);
  });

  testWidgets('control: places left are shown as before', (t) async {
    await open(t, _class(capacity: 12, booked: 3));
    expect(find.text('9 left'), findsOneWidget);
  });
}
