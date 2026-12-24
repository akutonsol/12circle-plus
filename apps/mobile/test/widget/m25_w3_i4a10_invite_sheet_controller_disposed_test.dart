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

// Mission 25 · W3 · I4A-10 (REVIEW_I4_ASYNC; coach-dashboard part): the
// "Invite a Client" sheet's email TextEditingController was never disposed:
// one leaked per sheet opened (a non-admin residual of H-14).
//
// It is now disposed with the sheet's own subtree (AdminDialogControllers,
// the H-14 helper): after the sheet's closing animation, when its field no
// longer listens. NOT when showModalBottomSheet returns, which is the START
// of that animation (the field is still drawn and would use a disposed
// controller).
//
// Harness: as m25_w3_i4a08_invite_sent_after_sheet_closed_test. MOCKED.
// HOW TO SEE IT FAIL: coach_dashboard_screen.dart from
// cplus-run/mission25/impl/W3/before/ (logs/I4A-10_dashboard_before.log).

const _uid = '00000000-0000-4000-8000-0000000c3a1d';

void _noop() {}

/// True once [c] has been disposed (ChangeNotifier asserts on use after).
bool _disposed(TextEditingController c) {
  try {
    c.addListener(_noop);
    c.removeListener(_noop);
    return false;
  } on FlutterError {
    return true;
  }
}

class _HeldInvites extends CoachRelationshipService {
  Completer<String>? gate;

  @override
  Future<String> sendInvite(String coachId, String email) =>
      (gate = Completer<String>()).future;
}

void main() {
  late _HeldInvites invites;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  setUp(() => invites = _HeldInvites());

  /// Opens the invite sheet; returns its email field's controller.
  Future<TextEditingController> openSheet(WidgetTester t) async {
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
    expect(find.text('Invite a Client'), findsOneWidget,
        reason: 'premise: the sheet is open');
    return t.widget<TextField>(find.byType(TextField).last).controller!;
  }

  testWidgets(
      'closed without sending: the email controller is disposed once the '
      'sheet has gone, not during its closing animation', (t) async {
    final c = await openSheet(t);
    await t.enterText(find.byType(TextField).last, 'typed@example.com');
    await t.tapAt(const Offset(500, 20)); // the scrim above the sheet
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));
    expect(find.text('Invite a Client'), findsOneWidget,
        reason: 'premise: mid-way through the closing animation');
    expect(_disposed(c), isFalse,
        reason: 'the field is still drawn: disposing now is too early');
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Invite a Client'), findsNothing,
        reason: 'premise: the sheet has gone');
    expect(t.takeException(), isNull,
        reason: 'nothing used the controller after it was disposed');
    expect(_disposed(c), isTrue,
        reason: 'THE defect: the sheet\'s controller leaked');
  });

  testWidgets(
      'sent: the sheet closes itself and its controller is disposed '
      'afterwards', (t) async {
    final c = await openSheet(t);
    await t.enterText(find.byType(TextField).last, 'new.client@example.com');
    await t.tap(find.text('Send Invite'));
    await t.pump();
    invites.gate!.complete('tok-1');
    await t.pump();
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Invite a Client'), findsNothing,
        reason: 'premise: the sheet closed after the send');
    expect(find.text('Invite sent!'), findsOneWidget);
    expect(t.takeException(), isNull);
    expect(_disposed(c), isTrue,
        reason: 'THE defect: the sheet\'s controller leaked');
  });

  testWidgets(
      'closed while the send is out: disposed with the sheet, and the '
      'answer that arrives later uses nothing of it', (t) async {
    final c = await openSheet(t);
    await t.enterText(find.byType(TextField).last, 'new.client@example.com');
    await t.tap(find.text('Send Invite'));
    await t.pump();
    await t.tapAt(const Offset(500, 20));
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Invite a Client'), findsNothing,
        reason: 'premise: the sheet has gone while the send is out');
    expect(_disposed(c), isTrue,
        reason: 'THE defect: the sheet\'s controller leaked');
    invites.gate!.completeError(Exception('offline'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    expect(t.takeException(), isNull);
  });
}
