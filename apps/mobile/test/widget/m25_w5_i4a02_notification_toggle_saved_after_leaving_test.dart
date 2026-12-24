import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/profile/presentation/notification_preferences_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump_until.dart';
import '../support/row_checking_postgrest.dart';
import '../support/session_switch.dart';

// M25 · I4A-02 (REVIEW_I4_ASYNC) · Profile › Notifications left while a
// toggle is still being saved.
//
// `_saveToggle` refreshed the profile with `ref.invalidate(...)` AFTER
// awaiting the server, inside the save's try. A member who went back
// meanwhile had disposed the screen, and Riverpod refuses `ref` then
// ("Cannot use "ref" after the widget was disposed"): the toggle WAS stored,
// but it was recorded as a failed save, and the profile kept the old value,
// so reopening the screen showed the setting as it was before. The provider
// container is now taken before the wait (M19 SA-7 (b), as Personal Info)
// and refreshed through it, for the member who saved only.
//
// MOCKED: the signed-in fake server with the profile write held; the profile
// read counts its runs and answers what the server stores. A base route
// watches the profile, as the Profile screen under this one does.
// HOW TO SEE IT FAIL: notification_preferences_screen.dart from
// cplus-run/mission25/impl/W5/before/.

const _uid = '00000000-0000-4000-8000-0000000a4a02';
const _other = '00000000-0000-4000-8000-0000000b4a02';

void main() {
  late RowCheckingPostgrest server;
  final reported = <AppFailure>[];
  var profileReads = 0;
  var storedWorkout = true;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() async {
    await signInAs(_uid);
    server.reset();
    reported.clear();
    profileReads = 0;
    storedWorkout = true;
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  final nav = GlobalKey<NavigatorState>();

  Future<void> open(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 2000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProfileProvider.overrideWith((ref) async {
          final user = ref.watch(currentUserProvider);
          profileReads++;
          if (user == null) return null;
          return {
            'id': user.id,
            'notif_workout_reminders': storedWorkout,
            'notif_checkin_reminders': true,
            'notif_coach_messages': true,
            'notif_progress_updates': true,
            'notif_challenges': false,
            'notif_community': false,
          };
        }),
      ],
      child: MaterialApp(
          home: Navigator(
              key: nav,
              onGenerateInitialRoutes: (_, __) => [
                    MaterialPageRoute<void>(
                        builder: (_) => Scaffold(
                            body: Consumer(
                                builder: (_, ref, __) => Text(
                                    'BASE ${ref.watch(currentUserProfileProvider).valueOrNull?['id']}')))),
                    MaterialPageRoute<void>(
                        builder: (_) => const NotificationPreferencesScreen()),
                  ])),
    ));
    await t.pumpAndSettle();
    expect(profileReads, 1, reason: 'premise: read once');
  }

  /// The toggle in the row titled [title] (its AnimatedAlign shows the value).
  Finder toggle(String title) => find.descendant(
      of: find.ancestor(of: find.text(title), matching: find.byType(Row)).first,
      matching: find.byType(AnimatedAlign));

  bool isOn(WidgetTester t, String title) =>
      t.widget<AnimatedAlign>(toggle(title)).alignment == Alignment.centerRight;

  /// Taps Workout Reminders off with the save held, and leaves the screen.
  Future<void> saveHeldThenLeave(WidgetTester t) async {
    await open(t);
    expect(isOn(t, 'Workout Reminders'), isTrue, reason: 'premise');
    server.gate = Completer<void>();
    await t.tap(toggle('Workout Reminders'));
    await pumpUntil(t, () => server.writes.isNotEmpty, what: 'the save is out');
    expect(server.writes.single, contains('"notif_workout_reminders":false'),
        reason: 'premise');
    storedWorkout = false; // what the server stores when it answers
    nav.currentState!.pop();
    await t.pumpAndSettle();
    expect(find.byType(NotificationPreferencesScreen), findsNothing,
        reason: 'premise: the screen is gone');
  }

  Iterable<AppFailure> saveFailures() => reported
      .where((f) => f.origin == 'NotificationPreferencesScreen._saveToggle')
      .toList();

  testWidgets(
      'a toggle stored after the member left is not recorded as a '
      'failure, and the profile is read again', (t) async {
    await saveHeldThenLeave(t);
    server.gate!.complete();
    await t.pumpAndSettle();
    expect(saveFailures(), isEmpty,
        reason: 'THE defect: a stored toggle was recorded as a failed save '
            '("Cannot use ref after the widget was disposed")');
    expect(profileReads, 2,
        reason: 'THE defect: the profile kept the value before the save');
  });

  testWidgets('reopened after that save, the screen shows the stored OFF',
      (t) async {
    await saveHeldThenLeave(t);
    server.gate!.complete();
    await t.pumpAndSettle();
    nav.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const NotificationPreferencesScreen()));
    await t.pumpAndSettle();
    expect(isOn(t, 'Workout Reminders'), isFalse,
        reason: 'THE defect: the old (ON) value was shown as stored');
  });

  testWidgets(
      'another member signed in before the save answered: their '
      'profile is not read again for it', (t) async {
    await saveHeldThenLeave(t);
    await t.runAsync(() => signInAs(_other));
    await t.pumpAndSettle();
    expect(find.text('BASE $_other'), findsOneWidget,
        reason: 'premise: the new member\'s profile is shown');
    final readsAfterSwitch = profileReads;
    server.gate!.complete();
    await t.pumpAndSettle();
    expect(profileReads, readsAfterSwitch,
        reason: 'the save was the previous member\'s');
    expect(saveFailures(), isEmpty);
  });

  testWidgets('control: saved while the screen is open, as before', (t) async {
    await open(t);
    await t.tap(toggle('Workout Reminders'));
    await t.pumpAndSettle();
    expect(isOn(t, 'Workout Reminders'), isFalse);
    expect(saveFailures(), isEmpty);
    expect(profileReads, 2, reason: 'the profile is read again');
  });
}
