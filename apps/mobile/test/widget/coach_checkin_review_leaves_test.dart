import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/data/weekly_checkin_service.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/checkins/presentation/coach_checkin_review_screen.dart';

import '../support/owned_writes_postgrest.dart';
import '../support/two_member_postgrest.dart';

/// P5-APP-04 (journey 10). Every way a coach reaches the review screen is
/// `context.go` (the coach nav's Check-ins tab, Needs You Today, the coach
/// directory), so there is no page under it. Back was `context.pop()`, which
/// throws "There is nothing to pop": Back did nothing, and sending the last
/// check-in in the queue said "Feedback submitted!" and then threw.

class _FakeCheckinService implements WeeklyCheckinService {
  final List<String> submitted = [];

  @override
  Future<bool> submitCoachFeedback({
    required String checkinId,
    required String message,
    required List<String> recommendations,
    required String coachName,
  }) async {
    submitted.add(checkinId);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

late _FakeCheckinService _service;

Future<void> _pump(WidgetTester tester, List<Map<String, dynamic>> queue) async {
  _service = _FakeCheckinService();
  final container = ProviderContainer(overrides: [
    coachSubmittedCheckinsProvider.overrideWith((ref) async => queue),
    selectedCoachCheckinProvider
        .overrideWith((ref) => queue.isEmpty ? null : queue.first),
    weeklyCheckinServiceProvider.overrideWithValue(_service),
    currentUserDisplayNameProvider.overrideWithValue('Coach Nadia'),
  ]);
  addTearDown(container.dispose);
  final router = GoRouter(
    initialLocation: '/coach-checkin-review',
    routes: [
      ShellRoute(
        builder: (_, __, child) => Scaffold(body: child),
        routes: [
          GoRoute(
              path: '/coach-dashboard',
              builder: (_, __) => const Text('AT /coach-dashboard')),
          GoRoute(
              path: '/coach-checkin-review',
              builder: (_, __) => const CoachCheckinReviewScreen()),
        ],
      ),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: MaterialApp.router(routerConfig: router),
  ));
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(OwnedWritesPostgrest());
    await signInAs(memberA);
  });

  final one = [
    {
      'id': 'a',
      'week_number': 14,
      'status': 'submitted',
      'user_profiles': {'first_name': 'Amara', 'last_name': 'Osei'},
    }
  ];

  testWidgets('Back from a check-in opened with go returns to the dashboard',
      (tester) async {
    await _pump(tester, one);
    await tester.tap(find.bySemanticsLabel('Back'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('AT /coach-dashboard'), findsOneWidget);
  });

  testWidgets('Back from the empty queue returns to the dashboard',
      (tester) async {
    await _pump(tester, const []);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('AT /coach-dashboard'), findsOneWidget);
  });

  testWidgets('sending the last check-in leaves for the dashboard, no throw',
      (tester) async {
    await _pump(tester, one);
    await tester.enterText(
        find.widgetWithText(TextField, "Write feedback for this client's week..."),
        'Great week.');
    final send = find.text('Send');
    await tester.ensureVisible(send);
    await tester.pumpAndSettle();
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(_service.submitted, ['a']);
    expect(tester.takeException(), isNull);
    expect(find.text('AT /coach-dashboard'), findsOneWidget);
  });
}
