import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/domain/whats_on_provider.dart';
import 'package:circle_fitness/features/classes/presentation/whats_on_view.dart';

/// M18 BK-1 · "What's on" is the Classes tab. Its class rows drew a "Book"
/// chip but nothing on the row could be tapped, so a member could not open a
/// class from the tab at all: no detail, no booking, no meeting link.
///
/// The detail screen reads the class from [selectedClassProvider], which is
/// what the old class card set before pushing `/class-detail`. A stand-in
/// route reads that provider back so this test stays off the network.
void main() {
  FitnessClass aClass(
          {String id = 'c1', String title = 'Reformer', bool booked = false}) =>
      FitnessClass(
        id: id,
        title: title,
        description: '',
        category: ClassCategory.strength,
        status: ClassStatus.upcoming,
        startTime: DateTime(2026, 9, 11, 18, 30),
        durationMinutes: 45,
        capacity: 10,
        bookedCount: 6,
        waitlistCount: 0,
        instructor:
            ClassInstructor(id: 'i', name: 'Nadia', role: 'coach', rating: 5),
        location: 'Studio 2',
        isVirtual: false,
        isBooked: booked,
        isWaitlisted: false,
        tags: const [],
      );

  Challenge aChallenge() => Challenge(
        id: 'ch1',
        title: 'September strength',
        description: '',
        type: ChallengeType.workout,
        status: ChallengeStatus.active,
        startDate: DateTime(2026, 9, 1),
        endDate: DateTime(2026, 9, 14, 20, 0),
        targetValue: 20,
        unit: 'sessions',
        myProgress: 0.4,
        participantCount: 24,
        leaderboard: const [],
        rewards: const [],
        badges: const [],
        isJoined: false,
        coachName: 'Nadia',
        emoji: '🏋️',
      );

  Future<void> mount(WidgetTester t, List<FitnessClass> classes,
      {List<Challenge> challenges = const []}) async {
    await t.binding.setSurfaceSize(const Size(420, 1200));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final router = GoRouter(routes: [
      GoRoute(
          path: '/', builder: (_, __) => const Scaffold(body: WhatsOnView())),
      GoRoute(
          path: '/class-detail',
          builder: (_, __) => Consumer(
                builder: (_, ref, __) => Scaffold(
                    body:
                        Text('DETAIL:${ref.watch(selectedClassProvider)?.id}')),
              )),
    ]);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWith((ref) => null),
        liveClassesFromDbProvider.overrideWith((ref) async => classes),
        whatsOnEventsProvider.overrideWith((ref) async => const []),
        liveChallengesProvider.overrideWith((ref) async => challenges),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    await t.pump();
    await t.pump();
  }

  testWidgets('tapping a class row opens THAT class', (t) async {
    await mount(t, [aClass(), aClass(id: 'c2', title: 'Spin')]);
    await t.tap(find.text('Spin'));
    await t.pumpAndSettle();
    expect(find.text('DETAIL:c2'), findsOneWidget);
  });

  testWidgets('the "Book" chip opens the class too', (t) async {
    await mount(t, [aClass()]);
    await t.tap(find.text('Book'));
    await t.pumpAndSettle();
    expect(find.text('DETAIL:c1'), findsOneWidget);
  });

  testWidgets('a booked class opens as well (where the meeting link is)',
      (t) async {
    await mount(t, [aClass(booked: true)]);
    await t.tap(find.text('Booked'));
    await t.pumpAndSettle();
    expect(find.text('DETAIL:c1'), findsOneWidget);
  });

  testWidgets('a screen reader hears the class row as a button named by it',
      (t) async {
    final handle = t.ensureSemantics();
    await mount(t, [aClass()]);
    expect(t.getSemantics(find.text('Reformer')),
        isSemantics(isButton: true, hasTapAction: true));
    expect(t.getSemantics(find.text('Reformer')).label, contains('Reformer'));
    handle.dispose();
  });

  // M18 · FT-7: the screen reader's own tap opens the class (the pointer tap
  // above goes to the GestureDetector, not to the Semantics action).
  testWidgets('the screen reader\'s tap opens THAT class', (t) async {
    final handle = t.ensureSemantics();
    await mount(t, [aClass(), aClass(id: 'c2', title: 'Spin')]);
    final node = t.getSemantics(find.text('Spin'));
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await t.pumpAndSettle();
    expect(find.text('DETAIL:c2'), findsOneWidget);
    handle.dispose();
  });

  testWidgets('a challenge row is not made into a class link', (t) async {
    await mount(t, const [], challenges: [aChallenge()]);
    await t.tap(find.text('September strength'));
    await t.pumpAndSettle();
    expect(find.textContaining('DETAIL:'), findsNothing);
  });
}
