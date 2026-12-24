import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/classes/data/live_class_service.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/widgets/class_card.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/profile/presentation/notification_preferences_screen.dart';
import 'package:circle_fitness/features/settings/presentation/settings_screen.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump_until.dart';
import '../support/row_checking_postgrest.dart';
import '../support/session_switch.dart';

// Mission 25 · FIX5 · M25-SEC-04 / M25-DI-06 / REVIEW_W7 N8: a refresh after
// a write follows the ACCOUNT, not the container taken before the wait.
//
// Each site takes its ProviderContainer (or a controller of it) before the
// write's first await (P0-FL-59d) and refreshes through it once the write
// lands, if the member who started it is still signed in. AccountScope gives
// every account generation its own container and disposes it at a switch.
// After A -> B -> A while the write was out, A is signed in again, but the
// container taken was A's FIRST one, disposed: the refresh did nothing (or
// was skipped), and A's new screens, which read before the write landed, kept
// the pre-write state until a reload. Nothing crossed accounts.
//
// Every site now refreshes through `refreshForAccount` (account_scope.dart):
// the container A's generation holds NOW. Three representative sites are
// driven here under the REAL AccountScope and the real auth client:
//  * Settings › Default Units (`_persistUnit`, settings_screen.dart),
//  * ClassCard › Book (`refreshClassesProvider`, class_card.dart),
//  * Notification Preferences (`_saveToggle`).
// Each also has the A -> B control: nothing is refreshed for B.
//
// MOCKED: support/row_checking_postgrest.dart (every write held on `gate`);
// the profile read and the class service are overridden on every
// generation's container (AccountScope.overrides), as the W5 / W6 tests do.
// HOW TO SEE IT FAIL: the three lib files from
// cplus-run/mission25/impl/FIX5/before/ (logs/SITES_before.log).

const _a = '00000000-0000-4000-8000-00000000f5a0';
const _b = '00000000-0000-4000-8000-00000000f5b0';

class _Classes implements LiveClassService {
  Completer<String>? held;
  int calls = 0;

  @override
  Future<String> bookClass(String classId) {
    calls++;
    return (held = Completer<String>()).future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

FitnessClass _class() => FitnessClass(
      id: 'c1',
      title: 'Morning HIIT',
      description: 'Sweat',
      category: ClassCategory.hiit,
      status: ClassStatus.upcoming,
      startTime: DateTime.now().add(const Duration(days: 1)),
      durationMinutes: 45,
      capacity: 20,
      bookedCount: 3,
      waitlistCount: 0,
      instructor:
          ClassInstructor(id: 'i1', name: 'Kim', role: 'Coach', rating: 4.8),
      location: 'Studio A',
      isVirtual: false,
      isBooked: false,
      isWaitlisted: false,
      tags: const [],
    );

void main() {
  late RowCheckingPostgrest server;
  final reported = <AppFailure>[];

  /// What the server stores, per member (`unit_preference`,
  /// `notif_workout_reminders`).
  final unit = <String, String>{};
  final workoutReminders = <String, bool>{};

  /// Profile reads, per member.
  final reads = <String, int>{};
  final classes = _Classes();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_a);
    await initSignedInSupabase(server);
  });

  setUp(() async {
    await signInAs(_a);
    server.reset();
    reported.clear();
    unit
      ..clear()
      ..addAll({_a: 'metric', _b: 'metric'});
    workoutReminders
      ..clear()
      ..addAll({_a: true, _b: true});
    reads.clear();
    classes
      ..held = null
      ..calls = 0;
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  final overrides = <Override>[
    currentUserProfileProvider.overrideWith((ref) async {
      final user = ref.watch(currentUserProvider);
      if (user == null) return null;
      reads[user.id] = (reads[user.id] ?? 0) + 1;
      return {
        'id': user.id,
        'role': 'client',
        'first_name': 'Ana',
        'last_name': 'Lee',
        'unit_preference': unit[user.id],
        'notif_workout_reminders': workoutReminders[user.id],
        'notif_checkin_reminders': true,
        'notif_coach_messages': true,
        'notif_progress_updates': true,
        'notif_challenges': false,
        'notif_community': false,
      };
    }),
    clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
    liveClassServiceProvider.overrideWithValue(classes),
  ];

  /// The app's scope over a base page showing [base], with [screen] pushed
  /// over it: each generation builds both again.
  Future<void> mount(WidgetTester t, Widget Function(WidgetRef) base,
      {Widget? screen}) async {
    await t.binding.setSurfaceSize(const Size(500, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(AccountScope(
      overrides: overrides,
      child: MaterialApp(
          home: Navigator(
              onGenerateInitialRoutes: (_, __) => [
                    MaterialPageRoute<void>(
                        builder: (_) => Scaffold(
                            body:
                                Consumer(builder: (_, ref, __) => base(ref)))),
                    if (screen != null)
                      MaterialPageRoute<void>(builder: (_) => screen),
                  ])),
    ));
    await t.pumpAndSettle();
  }

  Future<void> switchTo(WidgetTester t, String uid) async {
    await t.runAsync(() => signInAs(uid));
    await t.pumpAndSettle();
  }

  Finder base(String text) => find.text(text, skipOffstage: false);

  Future<void> unmount(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 6));
  }

  group('Settings › Default Units (_persistUnit)', () {
    Widget metric(WidgetRef ref) =>
        Text('BASE metric=${ref.watch(memberPrefersMetricProvider)}');

    Future<void> saveLbHeld(WidgetTester t) async {
      await mount(t, metric, screen: const SettingsScreen());
      expect(base('BASE metric=true'), findsOneWidget, reason: 'premise');
      server.gate = Completer<void>();
      await t.tap(find.text('LB').first);
      await pumpUntil(
          t, () => server.writes.any((w) => w.contains('unit_preference')),
          what: 'the save is out');
      expect(server.writes.single, contains('"unit_preference":"imperial"'),
          reason: 'premise: sent once, as A');
    }

    testWidgets(
        "THE defect: A -> B -> A while the unit save is out, then it lands: "
        "A's NEW screens follow the stored unit", (t) async {
      await saveLbHeld(t);
      await switchTo(t, _b);
      await switchTo(t, _a);
      expect(base('BASE metric=true'), findsOneWidget,
          reason: "premise: A's new generation read the unit before the save "
              'landed');
      final readsOfA = reads[_a]!;
      unit[_a] = 'imperial'; // stored when the server answers
      server.gate!.complete();
      await t.pumpAndSettle();
      expect(reads[_a], readsOfA + 1,
          reason: "FIX5: the profile was refreshed on A's FIRST (disposed) "
              'container, so it was not read again');
      expect(base('BASE metric=false'), findsOneWidget,
          reason: 'FIX5: A kept the old unit until a reload');
      expect(t.takeException(), isNull);
      expect(reported, isEmpty);
      await unmount(t);
    });

    testWidgets(
        'control: A -> B while it is out, then it lands: nothing is read '
        "again for B, and B's unit is untouched", (t) async {
      await saveLbHeld(t);
      await switchTo(t, _b);
      final readsOfB = reads[_b]!;
      unit[_a] = 'imperial';
      server.gate!.complete();
      await t.pumpAndSettle();
      expect(reads[_b], readsOfB, reason: "the save was A's");
      expect(base('BASE metric=true'), findsOneWidget);
      expect(t.takeException(), isNull);
      expect(reported, isEmpty);
      await unmount(t);
    });
  });

  group('ClassCard › Book (refreshClassesProvider)', () {
    Widget card(WidgetRef ref) => Column(children: [
          ClassCard(fitnessClass: _class(), index: 0),
          Text('BASE refresh=${ref.watch(refreshClassesProvider)}'),
        ]);

    Future<void> bookHeld(WidgetTester t) async {
      await mount(t, card);
      await t.pump(const Duration(seconds: 2)); // the entrance animation
      await t.tap(find.text('Book'));
      await t.pump();
      expect(classes.calls, 1, reason: 'premise: the booking is out');
      expect(base('BASE refresh=0'), findsOneWidget, reason: 'premise');
    }

    testWidgets(
        'THE defect: A -> B -> A while the booking is out, then it lands: '
        "A's NEW class list is read again", (t) async {
      await bookHeld(t);
      await switchTo(t, _b);
      await switchTo(t, _a);
      expect(base('BASE refresh=0'), findsOneWidget,
          reason: "premise: A's new generation, not yet refreshed");
      classes.held!.complete('confirmed');
      await t.pumpAndSettle();
      expect(base('BASE refresh=1'), findsOneWidget,
          reason: "FIX5: the controller taken was A's FIRST container's, "
              'gone: the bump was skipped and the list kept the class unbooked');
      expect(t.takeException(), isNull);
      expect(reported, isEmpty);
      await unmount(t);
    });

    testWidgets(
        "control: A -> B while it is out, then it lands: B's list is not "
        'refreshed for it', (t) async {
      await bookHeld(t);
      await switchTo(t, _b);
      classes.held!.complete('confirmed');
      await t.pumpAndSettle();
      expect(base('BASE refresh=0'), findsOneWidget);
      expect(t.takeException(), isNull);
      expect(reported, isEmpty);
      await unmount(t);
    });

    testWidgets('control: no switch: the list is refreshed, as before',
        (t) async {
      await bookHeld(t);
      classes.held!.complete('confirmed');
      await t.pumpAndSettle();
      expect(base('BASE refresh=1'), findsOneWidget);
      expect(reported, isEmpty);
      await unmount(t);
    });
  });

  group('Notification Preferences (_saveToggle)', () {
    Widget workout(WidgetRef ref) => Text(
        'BASE workout=${ref.watch(currentUserProfileProvider).valueOrNull?['notif_workout_reminders']}');

    /// The toggle in the row titled [title] (as the W5 test finds it).
    Finder toggle(String title) => find.descendant(
        of: find
            .ancestor(of: find.text(title), matching: find.byType(Row))
            .first,
        matching: find.byType(AnimatedAlign));

    Future<void> toggleOffHeld(WidgetTester t) async {
      await mount(t, workout, screen: const NotificationPreferencesScreen());
      expect(base('BASE workout=true'), findsOneWidget, reason: 'premise');
      server.gate = Completer<void>();
      await t.tap(toggle('Workout Reminders'));
      await pumpUntil(t, () => server.writes.isNotEmpty,
          what: 'the save is out');
      expect(server.writes.single, contains('"notif_workout_reminders":false'),
          reason: 'premise: sent once, as A');
    }

    testWidgets(
        'THE defect: A -> B -> A while the toggle save is out, then it lands: '
        "A's NEW screens show the stored OFF", (t) async {
      await toggleOffHeld(t);
      await switchTo(t, _b);
      await switchTo(t, _a);
      expect(base('BASE workout=true'), findsOneWidget,
          reason: "premise: A's new generation read it before the save landed");
      final readsOfA = reads[_a]!;
      workoutReminders[_a] = false;
      server.gate!.complete();
      await t.pumpAndSettle();
      expect(reads[_a], readsOfA + 1,
          reason: "FIX5: refreshed on A's FIRST (disposed) container");
      expect(base('BASE workout=false'), findsOneWidget);
      expect(t.takeException(), isNull);
      expect(reported, isEmpty);
      await unmount(t);
    });

    testWidgets(
        'control: A -> B while it is out, then it lands: nothing is read '
        'again for B', (t) async {
      await toggleOffHeld(t);
      await switchTo(t, _b);
      final readsOfB = reads[_b]!;
      workoutReminders[_a] = false;
      server.gate!.complete();
      await t.pumpAndSettle();
      expect(reads[_b], readsOfB);
      expect(base('BASE workout=true'), findsOneWidget);
      expect(t.takeException(), isNull);
      expect(reported, isEmpty);
      await unmount(t);
    });
  });
}
