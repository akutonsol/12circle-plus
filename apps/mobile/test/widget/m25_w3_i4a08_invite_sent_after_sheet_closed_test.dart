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

// Mission 25 · W3 · I4A-08 (REVIEW_I4_ASYNC): the coach's "Invite a Client"
// sheet said "Invite sent!" only while the sheet was still open.
//
// The insert and the invite email take seconds. A coach who drags the sheet
// down meanwhile was told nothing when the invite went out (a failure WAS
// said, through the page's messenger captured before the await). Reopening
// the sheet found Send Invite enabled again, so the coach sent it again and
// the prospect got two invites and two emails.
//
// The outcome is now said either way, through the same captured messenger;
// the sheet is closed only if it is still open. Wording unchanged ("Invite
// sent!").
//
// Harness: the real screen, every list it reads overridden; the invite goes
// to a fake CoachRelationshipService whose send is held until the test lets
// it answer. MOCKED. HOW TO SEE IT FAIL: coach_dashboard_screen.dart from
// cplus-run/mission25/impl/W3/before/ (logs/I4A-08_before.log).

const _uid = '00000000-0000-4000-8000-0000000c3a08';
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

void main() {
  late _HeldInvites invites;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  setUp(() => invites = _HeldInvites());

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
        sentInvitesProvider.overrideWith((ref) async => const []),
      ],
      child: const MaterialApp(home: CoachDashboardScreen()),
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

  /// Drags the sheet away, as a coach does: a tap on the scrim above it.
  Future<void> dismissSheet(WidgetTester t) async {
    await t.tapAt(const Offset(500, 20));
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Invite a Client'), findsNothing,
        reason: 'premise: the sheet is gone before the send answers');
  }

  testWidgets(
      'an invite that goes out after the sheet was closed still says '
      '"Invite sent!"', (t) async {
    await sendHeld(t);
    await dismissSheet(t);
    invites.gate!.complete('tok-1');
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    expect(find.text(_sent), findsOneWidget,
        reason: 'THE defect: the invite went out and nothing said so, so the '
            'coach sent it again');
    expect(find.text(_failed), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'control: a failure after the sheet was closed is said, as before',
      (t) async {
    await sendHeld(t);
    await dismissSheet(t);
    invites.gate!.completeError(Exception('offline'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    expect(find.text(_failed), findsOneWidget);
    expect(find.text(_sent), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'control: with the sheet still open, it closes and says "Invite '
      'sent!" once', (t) async {
    await sendHeld(t);
    invites.gate!.complete('tok-1');
    await t.pump();
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Invite a Client'), findsNothing,
        reason: 'the sheet closed');
    expect(find.text(_sent), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
