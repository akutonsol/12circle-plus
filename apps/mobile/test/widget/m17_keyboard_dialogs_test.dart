import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:circle_fitness/features/home/presentation/home_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-6 · two forms with a text field that did not fit with the
// keyboard up: the member's Rate Your Coach dialog (Home) and the coach's
// Invite a Client sheet (dashboard, Requests).
//
// Neither could scroll. With the keypad up on a short phone — and at large
// text on any phone — the content was taller than the room left, the Column
// overflowed, and Submit / Send Invite were cut off. The dialog is now
// `scrollable` (as the P0-FL-58 dialogs), the sheet's column scrolls; both
// keep their look when they fit (the controls).
//
// The keyboard is the view's bottom inset, as the platform reports it.
// MOCKED: fake PostgREST, overridden providers.
// HOW TO SEE IT FAIL: home_screen.dart and coach_dashboard_screen.dart from
// cplus-run/mission17/before_copies/ux6/ (failfirst/m17_ux6_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000017d1';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  /// A phone [w]×[h] at text [s] with a [keyboard]-tall keypad up.
  void phone(WidgetTester t, num w, double h, double s, double keyboard) {
    fitWindow(t, w, h, s);
    t.view.viewInsets = FakeViewPadding(bottom: keyboard);
  }

  double keyboardTop(WidgetTester t) =>
      t.view.physicalSize.height - t.view.viewInsets.bottom;

  Future<void> pumpFor(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// [button] can be scrolled into view above the keypad.
  Future<void> expectReachable(
      WidgetTester t, Finder button, String name) async {
    await t.ensureVisible(button);
    await pumpFor(t);
    expect(t.getRect(button).bottom, lessThanOrEqualTo(keyboardTop(t)),
        reason: 'THE defect: $name was under the keyboard or cut off');
  }

  group('Rate Your Coach', () {
    Future<void> open(WidgetTester t) async {
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
                onPressed: () => showRateCoachDialogForTest(context, 'coach-1'),
                child: const Text('open')),
          ),
        ),
      ));
      await t.tap(find.text('open'));
      await pumpFor(t);
    }

    for (final (w, h, s, kb) in [
      (320, 568.0, 1.0, 260.0),
      (390, 844.0, 2.0, 300.0),
      (320, 568.0, 2.0, 260.0),
    ]) {
      testWidgets(
          '$w×${h.toInt()}, text $s×, keypad ${kb.toInt()}: no '
          'overflow, Submit reachable', (t) async {
        phone(t, w, h, s, kb);
        final seen = recordOverflows();
        await open(t);
        await t.enterText(find.byType(TextField), 'Great sessions');
        await pumpFor(t);
        expect(overflowsIn(t, seen, find.byType(AlertDialog)), isEmpty,
            reason: 'THE defect: the dialog overflowed');
        await expectReachable(t, find.text('Submit'), 'Submit');
      });
    }

    testWidgets('control: with room, the dialog does not scroll', (t) async {
      phone(t, 390, 844, 1.0, 0);
      await open(t);
      // A scrollable AlertDialog scrolls its title and its content apart.
      final scrolls = t.stateList<ScrollableState>(find.descendant(
          of: find.byType(AlertDialog), matching: find.byType(Scrollable)));
      expect(scrolls, isNotEmpty);
      for (final scroll in scrolls) {
        expect(scroll.position.maxScrollExtent, 0);
      }
    });
  });

  group('Invite a Client', () {
    /// Opened on a large window (the dashboard builds its Requests list
    /// lazily), then the phone, text size and keypad under test are applied:
    /// the sheet is what is tested, and it lays itself out again.
    Future<void> open(WidgetTester t) async {
      t.view
        ..physicalSize = const Size(1000, 2000)
        ..devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [
          currentUserProvider
              .overrideWithValue(Supabase.instance.client.auth.currentUser),
          coachClientsProvider.overrideWith((ref) async => const []),
          clientCheckinsProvider.overrideWith((ref) async => const []),
          clientWorkoutLogsProvider.overrideWith((ref) async => const []),
          coachNotificationsProvider
              .overrideWith((ref) => Stream.value(const [])),
          currentUserProfileProvider.overrideWith((ref) async => null),
          currentUserDisplayNameProvider.overrideWithValue('Coach'),
          pendingRequestsProvider.overrideWith((ref) async => const []),
          coachSubmittedCheckinsProvider.overrideWith((ref) async => const []),
          coachLeaderboardProvider.overrideWith((ref) async => const []),
          coachTriageSignalsProvider.overrideWith((ref) async => const []),
          coachAiSignalsProvider.overrideWith((ref) async => const []),
          sentInvitesProvider.overrideWith((ref) async => const []),
        ],
        child: const MaterialApp(home: CoachDashboardScreen()),
      ));
      await pumpFor(t);
      await t.tap(find.text('Requests').first);
      await pumpFor(t);
      final invite = find.text('Invite Client by Email');
      await t.ensureVisible(invite);
      await t.tap(invite);
      await pumpFor(t);
    }

    Finder sheet() => find
        .ancestor(
            of: find.text('Invite a Client'), matching: find.byType(Padding))
        .first;

    for (final (w, h, s, kb) in [
      (320, 568.0, 2.0, 260.0),
      (390, 844.0, 3.0, 300.0),
    ]) {
      testWidgets(
          '$w×${h.toInt()}, text $s×, keypad ${kb.toInt()}: no '
          'overflow, Send Invite reachable', (t) async {
        await open(t);
        expect(find.text('Invite a Client'), findsOneWidget, reason: 'premise');
        phone(t, w, h, s, kb);
        final seen = recordOverflows();
        await pumpFor(t);
        expect(overflowsIn(t, seen, sheet()), isEmpty,
            reason: 'THE defect: the sheet overflowed');
        await expectReachable(t, find.text('Send Invite'), 'Send Invite');
        await t.pumpWidget(const SizedBox());
        await pumpFor(t);
      });
    }
  });
}
