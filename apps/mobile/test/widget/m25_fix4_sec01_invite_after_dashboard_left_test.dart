import 'dart:async';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/coach/data/coach_relationship_service.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 25 · FIX4 · M25-SEC-01 = M25-A11Y-04 (item4 REVIEW_ITEM4_SECURITY /
// REVIEW_ITEM4_A11Y): I4A-08 ("Invite sent!" said even after the sheet was
// closed) was fixed for one route only.
//
// The coach tabs are a plain ShellRoute: tapping another tab disposes
// CoachDashboardScreen. The success path used the dashboard's `ref`
// (`ref.invalidate(sentInvitesProvider)`) after the send's await. Once the
// dashboard was gone that threw ("Cannot use ref after the widget was
// disposed") before the captured messenger said "Invite sent!", so the invite
// was stored, nothing was said, and the coach sent it again.
//
// Now the container is taken before the await (as the I4A-04 sites do) and
// the invites are refreshed through it, and each SnackBar is said only while
// the messenger captured before the await is still mounted (I4A-X3-F6): when
// the whole app tree went (A -> B -> A), the outcome is not said into it.
//
// Harness: m25_w3_i4a08_invite_sent_after_sheet_closed_test's (the real
// screen, every list it reads overridden; the send held until the test lets
// it answer). The "tab switch" swaps the dashboard for another page under the
// same MaterialApp, as the shell's navigator does. MOCKED.
// HOW TO SEE IT FAIL: coach_dashboard_screen.dart from
// cplus-run/mission25/impl/FIX4/before/ (logs/SEC-01_before.log).

const _uid = '00000000-0000-4000-8000-0000000f4501';
const _sent = 'Invite sent!';
const _failed =
    "Couldn't send the invite — check your connection and try again.";

class _HeldInvites extends CoachRelationshipService {
  final sends = <String>[];
  Completer<String>? gate;

  @override
  Future<String> sendInvite(String coachId, String email) {
    sends.add(email);
    return (gate = Completer<String>()).future;
  }
}

/// The page a tab switch shows instead of the dashboard.
class _OtherTab extends StatelessWidget {
  const _OtherTab();

  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Center(child: Text('Clients tab')));
}

void main() {
  late _HeldInvites invites;
  late ValueNotifier<bool> onDashboard;
  late ValueNotifier<int> appGeneration;
  var invitesReads = 0;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  setUp(() {
    invites = _HeldInvites();
    onDashboard = ValueNotifier(true);
    appGeneration = ValueNotifier(0);
    invitesReads = 0;
  });

  /// Opens the sheet from the Requests tab and taps Send Invite; the send is
  /// then held.
  Future<void> sendHeld(WidgetTester t) async {
    t.view.physicalSize = const Size(1000, 2000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        coachRelServiceProvider.overrideWithValue(invites),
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
        coachTriageSignalsProvider
            .overrideWith((ref) async => ownedBy(_uid, <ClientSignals>[])),
        coachAiSignalsProvider.overrideWith((ref) async => const []),
        sentInvitesProvider.overrideWith((ref) async {
          invitesReads++;
          return const [];
        }),
      ],
      // A new generation is a new MaterialApp (its messenger included), in
      // the same ProviderScope.
      child: ValueListenableBuilder<int>(
        valueListenable: appGeneration,
        builder: (_, gen, __) => MaterialApp(
          key: ValueKey(gen),
          home: ValueListenableBuilder<bool>(
            valueListenable: onDashboard,
            builder: (_, dash, __) =>
                dash ? const CoachDashboardScreen() : const _OtherTab(),
          ),
        ),
      ),
    ));
    for (var i = 0; i < 4; i++) {
      await t.pump();
    }
    await t.tap(find.text('Requests').first);
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.text('Invite Client by Email'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    await t.enterText(find.byType(TextField).last, 'new.client@example.com');
    await t.tap(find.text('Send Invite'));
    await t.pump();
    expect(invites.sends, ['new.client@example.com'],
        reason: 'premise: the invite is being sent');
    expect(find.text('Invite a Client'), findsOneWidget,
        reason: 'premise: the sheet is open while it sends');
  }

  /// Closes the sheet, as a coach does: a tap on the scrim above it.
  Future<void> dismissSheet(WidgetTester t) async {
    await t.tapAt(const Offset(500, 20));
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Invite a Client'), findsNothing,
        reason: 'premise: the sheet is gone before the send answers');
  }

  /// Taps another tab: the dashboard is disposed.
  Future<void> leaveDashboard(WidgetTester t) async {
    onDashboard.value = false;
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    expect(find.byType(CoachDashboardScreen), findsNothing,
        reason: 'premise: the dashboard is disposed');
    expect(find.text('Clients tab'), findsOneWidget);
  }

  testWidgets(
      'THE defect: the coach closed the sheet and left the dashboard while '
      'the invite was out — it lands, "Invite sent!" is said, nothing throws',
      (t) async {
    await sendHeld(t);
    await dismissSheet(t);
    await leaveDashboard(t);
    final reads = invitesReads;
    invites.gate!.complete('tok-1');
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    expect(t.takeException(), isNull,
        reason: "THE defect: the disposed dashboard's ref threw first");
    expect(find.text(_sent), findsOneWidget,
        reason: 'THE defect: the invite went out and nothing said so, so the '
            'coach sent it again');
    expect(find.text(_failed), findsNothing);
    // Nobody watches the sent list on the other tab; it is invalidated, so
    // the next one to read it reads it again.
    onDashboard.value = true;
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.text('Requests').first);
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(invitesReads, greaterThan(reads),
        reason: 'the sent invites are read again after the send');
  });

  testWidgets(
      'control: the dashboard still open — the sent list is read again and '
      '"Invite sent!" is said once, as before', (t) async {
    await sendHeld(t);
    final reads = invitesReads;
    invites.gate!.complete('tok-1');
    await t.pump();
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Invite a Client'), findsNothing,
        reason: 'the sheet closed');
    expect(find.text(_sent), findsOneWidget);
    expect(invitesReads, greaterThan(reads),
        reason: 'the refresh goes through the captured container');
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'the whole app tree (and its messenger) went while the invite was out '
      '(A -> B -> A): the success is not said into a disposed messenger',
      (t) async {
    await sendHeld(t);
    await dismissSheet(t);
    appGeneration.value++;
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    expect(find.byType(CoachDashboardScreen), findsOneWidget,
        reason: 'premise: a new tree, a new dashboard');
    invites.gate!.complete('tok-1');
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    expect(t.takeException(), isNull,
        reason: "the old tree's messenger was disposed: showSnackBar on it "
            'threw');
    expect(find.text(_sent), findsNothing,
        reason: "the new tree's messenger was not the one captured");
  });

  testWidgets(
      'the same for a failure: not said into a disposed messenger, and '
      'nothing throws', (t) async {
    await sendHeld(t);
    await dismissSheet(t);
    appGeneration.value++;
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    invites.gate!.completeError(Exception('offline'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    expect(t.takeException(), isNull);
    expect(find.text(_failed), findsNothing);
  });

  testWidgets(
      'control: a failure after the dashboard was left is still said (its '
      'messenger is alive)', (t) async {
    await sendHeld(t);
    await dismissSheet(t);
    await leaveDashboard(t);
    invites.gate!.completeError(Exception('offline'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    expect(find.text(_failed), findsOneWidget);
    expect(find.text(_sent), findsNothing);
    expect(t.takeException(), isNull);
  });
}
