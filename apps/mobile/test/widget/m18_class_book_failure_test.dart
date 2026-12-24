import 'dart:async';
import 'dart:io';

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

/// M18 BK-4 · the class detail's "Book Class" awaited the booking with no
/// `try` and no in-flight flag. A failed booking showed nothing, was recorded
/// nowhere, and left the button live, so every tap sent another booking. Now
/// that What's on opens classes (BK-1) this is the member's booking path.
const _uid = '00000000-0000-4000-8000-0000000b0004';

class _Failing extends LiveClassService {
  int calls = 0;
  @override
  Future<String> bookClass(String classId) async {
    calls++;
    throw const SocketException('offline');
  }
}

class _Slow extends LiveClassService {
  int calls = 0;
  final gate = Completer<String>();
  @override
  Future<String> bookClass(String classId) {
    calls++;
    return gate.future;
  }
}

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });
  final reported = <AppFailure>[];
  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  FitnessClass aClass() => FitnessClass(
        id: 'c1',
        title: 'Kettlebell Complexes',
        description: 'Full-body kettlebell complexes.',
        category: ClassCategory.strength,
        status: ClassStatus.upcoming,
        startTime: DateTime.now().add(const Duration(days: 2)),
        durationMinutes: 45,
        capacity: 12,
        bookedCount: 3,
        waitlistCount: 0,
        instructor: ClassInstructor(
            id: 'i1', name: 'Nadia', role: 'coach', rating: 4.9),
        location: 'Studio 2',
        isVirtual: false,
        isBooked: false,
        isWaitlisted: false,
        tags: const [],
      );

  testWidgets('a failed booking is said, and the screen stays', (t) async {
    final svc = _Failing();
    await _openDetail(t, svc, aClass);
    await t.tap(find.text('Book Class'));
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(svc.calls, 1);
    expect(find.textContaining("Couldn't book this class"), findsOneWidget);
    expect(find.text('Book Class'), findsOneWidget,
        reason: 'the member is left where they can try again');
    expect(t.takeException(), isNull);
    // M18 · FT-8: the failure is recorded, and the button works again.
    expect(reported.map((f) => f.origin), contains('ClassDetailScreen.book'));
    await t.tap(find.text('Book Class'));
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(svc.calls, 2, reason: 'a second try after a failure is sent');
  });

  testWidgets('a second tap while booking sends nothing more', (t) async {
    final svc = _Slow();
    await _openDetail(t, svc, aClass);
    await t.tap(find.text('Book Class'));
    await t.pump();
    await t.tap(find.text('Book Class'), warnIfMissed: false);
    await t.pump();
    expect(svc.calls, 1);
    svc.gate.complete('confirmed');
    for (var i = 0; i < 8; i++) {
      await t.pump(const Duration(milliseconds: 250));
    }
    expect(find.text('LIST'), findsOneWidget,
        reason: 'a booking that worked still returns to the list');
  });
}

Future<void> _openDetail(
    WidgetTester t, LiveClassService svc, FitnessClass Function() cls) async {
  await t.binding.setSurfaceSize(const Size(420, 2400));
  addTearDown(() => t.binding.setSurfaceSize(null));
  final router = GoRouter(routes: [
    GoRoute(path: '/', builder: (_, __) => const Scaffold(body: Text('LIST'))),
    GoRoute(path: '/d', builder: (_, __) => const ClassDetailScreen()),
  ]);
  addTearDown(router.dispose);
  await t.pumpWidget(ProviderScope(
    overrides: [
      selectedClassProvider.overrideWith((ref) => cls()),
      liveClassServiceProvider.overrideWithValue(svc),
    ],
    child: MaterialApp.router(routerConfig: router),
  ));
  router.push('/d');
  await t.pump();
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 250));
  }
}
