import 'package:circle_fitness/core/widgets/named_icon_button.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 25 · W3 · EA-I4-15 (REVIEW_I4_ERRORS_A11Y I4-15): the coach's
// unread badge on the bell was a fixed 16 x 16 circle holding an 8 px count.
// The count is text, so it grows with the member's text size; the box did
// not, and at large text "9+" (or a single digit) was cut off inside it.
//
// The box is now at LEAST 16 x 16 and grows with its text: a circle for one
// digit, a pill for "9+" (as the member's bell, shared/widgets/
// app_scaffold.dart). At 1x it is 16 x 16 as before.
//
// Harness: the real screen, its reads overridden with rows (as
// m17_coach_dashboard_fit_test). MOCKED. HOW TO SEE IT FAIL:
// coach_dashboard_screen.dart from cplus-run/mission25/impl/W3/before/
// (logs/EA-I4-15_before.log).

const _uid = '00000000-0000-4000-8000-0000000c3a15';

Map<String, dynamic> _unread(int i) => {
      'id': 'n-$i',
      'recipient_id': _uid,
      'type': 'new_client',
      'title': 'New client $i',
      'body': '',
      'read': false,
      'created_at': '2026-12-01T10:00:00Z',
    };

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  Future<void> show(WidgetTester t,
      {required int unread, double scale = 1}) async {
    t.view.physicalSize = const Size(1000, 2000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        coachClientsProvider.overrideWith((ref) async => const []),
        clientCheckinsProvider.overrideWith((ref) async => const []),
        clientWorkoutLogsProvider.overrideWith((ref) async => const []),
        coachNotificationsProvider.overrideWith((ref) => Stream.value(
            ownedBy(_uid, [for (var i = 0; i < unread; i++) _unread(i)]))),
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
      child: MaterialApp(
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!),
        home: const CoachDashboardScreen(),
      ),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// The badge: the box drawn around [count].
  RenderBox badgeOf(WidgetTester t, String count) =>
      t.renderObject<RenderBox>(find
          .ancestor(of: find.text(count), matching: find.byType(DecoratedBox))
          .first);

  /// [count] is drawn whole: its paragraph is as large as its text needs, and
  /// lies inside the badge.
  void expectWhole(WidgetTester t, String count) {
    final p = t.renderObject<RenderParagraph>(find.text(count));
    final needW = p.getMaxIntrinsicWidth(double.infinity);
    final needH = p.getMaxIntrinsicHeight(double.infinity);
    expect(p.size.width + 0.5, greaterThanOrEqualTo(needW),
        reason: 'THE defect: "$count" is ${p.size.width} wide in its box and '
            'needs $needW: cut off');
    expect(p.size.height + 0.5, greaterThanOrEqualTo(needH),
        reason: 'THE defect: "$count" is ${p.size.height} high in its box '
            'and needs $needH: cut off');
    final text = t.getRect(find.text(count));
    final box = badgeOf(t, count);
    final boxRect =
        box.localToGlobal(Offset.zero) & box.size; // the badge's own rect
    expect(boxRect.inflate(0.5).contains(text.topLeft), isTrue);
    expect(boxRect.inflate(0.5).contains(text.bottomRight), isTrue);
  }

  for (final scale in const [2.0, 3.0]) {
    testWidgets('at ${scale}x text, "9+" is drawn whole in its badge',
        (t) async {
      await show(t, unread: 12, scale: scale);
      expect(find.text('9+'), findsOneWidget, reason: 'premise: the badge');
      expectWhole(t, '9+');
    });

    testWidgets('at ${scale}x text, one digit is drawn whole in its badge',
        (t) async {
      await show(t, unread: 5, scale: scale);
      expect(find.text('5'), findsOneWidget, reason: 'premise: the badge');
      expectWhole(t, '5');
    });
  }

  testWidgets('control: at 1x a one-digit badge is 16 x 16, as before',
      (t) async {
    await show(t, unread: 5);
    expect(badgeOf(t, '5').size, const Size(16, 16));
    expectWhole(t, '5');
  });

  testWidgets('control: no unread, no badge', (t) async {
    await show(t, unread: 0);
    final bell = find.byWidgetPredicate(
        (w) => w is NamedIconButton && w.label == 'Notifications');
    expect(bell, findsOneWidget, reason: 'premise: the bell');
    expect(find.descendant(of: bell, matching: find.byType(Text)), findsNothing,
        reason: 'no count on the bell');
  });
}
