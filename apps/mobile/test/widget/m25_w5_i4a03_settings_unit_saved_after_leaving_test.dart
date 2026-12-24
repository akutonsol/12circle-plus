import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/settings/presentation/settings_screen.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump_until.dart';
import '../support/row_checking_postgrest.dart';
import '../support/session_switch.dart';

// M25 · I4A-03 (REVIEW_I4_ASYNC) · Settings › Default Units left while the
// unit is still being saved.
//
// `_persistUnit` refreshed the profile with `ref.invalidate(...)` AFTER
// awaiting the server, inside the save's try. A member who left Settings
// meanwhile had disposed the screen, and Riverpod refuses `ref` then: the
// unit WAS stored, but it was recorded as a `settings.persistUnit` failure,
// and every load in the app (memberPrefersMetricProvider) stayed in the old
// unit. The provider container is now taken before the wait (M19 SA-7 (b),
// as this screen's coaching-mode sheet does) and refreshed through it, for
// the member who saved only.
//
// MOCKED: the signed-in fake server with the profile write held; the profile
// read counts its runs and answers what the server stores. A base route
// shows memberPrefersMetricProvider, as any screen showing a load does.
// HOW TO SEE IT FAIL: settings_screen.dart from
// cplus-run/mission25/impl/W5/before/.

const _uid = '00000000-0000-4000-8000-0000000a4a03';
const _other = '00000000-0000-4000-8000-0000000b4a03';

void main() {
  late RowCheckingPostgrest server;
  final reported = <AppFailure>[];
  var profileReads = 0;
  var storedUnit = 'metric';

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
    storedUnit = 'metric';
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  final nav = GlobalKey<NavigatorState>();

  Future<void> open(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 3000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProfileProvider.overrideWith((ref) async {
          final user = ref.watch(currentUserProvider);
          profileReads++;
          if (user == null) return null;
          return {
            'id': user.id,
            'role': 'client',
            'first_name': 'Ana',
            'last_name': 'Lee',
            'unit_preference': storedUnit,
          };
        }),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
      ],
      child: MaterialApp(
          home: Navigator(
              key: nav,
              onGenerateInitialRoutes: (_, __) => [
                    MaterialPageRoute<void>(
                        builder: (_) => Scaffold(
                            body: Consumer(
                                builder: (_, ref, __) => Text(
                                    'BASE metric=${ref.watch(memberPrefersMetricProvider)}')))),
                    MaterialPageRoute<void>(
                        builder: (_) => const SettingsScreen()),
                  ])),
    ));
    await t.pumpAndSettle();
    expect(profileReads, 1, reason: 'premise: read once');
  }

  /// Taps LB with the save held, and leaves Settings.
  Future<void> saveHeldThenLeave(WidgetTester t) async {
    await open(t);
    server.gate = Completer<void>();
    await t.tap(find.text('LB').first);
    await pumpUntil(
        t, () => server.writes.any((w) => w.contains('unit_preference')),
        what: 'the save is out');
    expect(server.writes.single, contains('"unit_preference":"imperial"'),
        reason: 'premise');
    storedUnit = 'imperial'; // what the server stores when it answers
    nav.currentState!.pop();
    await t.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsNothing,
        reason: 'premise: the screen is gone');
    expect(find.text('BASE metric=true'), findsOneWidget, reason: 'premise');
  }

  Iterable<AppFailure> unitFailures() =>
      reported.where((f) => f.origin == 'settings.persistUnit').toList();

  testWidgets(
      'a unit stored after the member left is not recorded as a '
      'failure, and the app follows the stored unit', (t) async {
    await saveHeldThenLeave(t);
    server.gate!.complete();
    await t.pumpAndSettle();
    expect(unitFailures(), isEmpty,
        reason: 'THE defect: a stored unit was recorded as a failed save '
            '("Cannot use ref after the widget was disposed")');
    expect(profileReads, 2,
        reason: 'THE defect: the profile was not read again');
    expect(find.text('BASE metric=false'), findsOneWidget,
        reason: 'THE defect: loads stayed in the old unit app-wide');
  });

  testWidgets(
      'another member signed in before the save answered: their '
      'profile is not read again for it', (t) async {
    await saveHeldThenLeave(t);
    await t.runAsync(() => signInAs(_other));
    await t.pumpAndSettle();
    final readsAfterSwitch = profileReads;
    expect(readsAfterSwitch, greaterThan(1),
        reason: 'premise: the new member\'s profile was read');
    server.gate!.complete();
    await t.pumpAndSettle();
    expect(profileReads, readsAfterSwitch,
        reason: 'the save was the previous member\'s');
    expect(unitFailures(), isEmpty);
  });

  testWidgets('control: saved while Settings is open, as before', (t) async {
    await open(t);
    storedUnit = 'imperial';
    await t.tap(find.text('LB').first);
    await t.pumpAndSettle();
    expect(unitFailures(), isEmpty);
    expect(profileReads, 2, reason: 'the profile is read again');
    nav.currentState!.pop();
    await t.pumpAndSettle();
    expect(find.text('BASE metric=false'), findsOneWidget);
  });
}
