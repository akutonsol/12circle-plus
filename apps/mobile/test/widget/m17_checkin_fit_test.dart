import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/data/models/checkin_model.dart';
import 'package:circle_fitness/features/checkins/data/weekly_checkin_service.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/checkins/presentation/checkin_detail_screen.dart';
import 'package:circle_fitness/features/checkins/presentation/checkin_hub_sections.dart'
    show checkinHistoryProvider;
import 'package:circle_fitness/features/checkins/presentation/coach_checkin_review_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-26 · a check-in, read by the member and by the coach, at
// large text.
//
// Found by a fit-matrix sweep of the check-in detail (member) and the coach's
// check-in review:
//  * Check-in detail: the coach's name and "Replied <day>" shared a Row with a
//    Spacer and neither could wrap — a long name overflowed at every size
//    (in a real font from about 40 characters at 1x); and each answer's value
//    ("7.5 hours average") could not wrap beside its label from 1.3x.
//  * Coach review: the client's name and week line were unbounded beside the
//    score (a long name overflowed at every size); each summary row's label
//    and value, and the "They wrote" heading, could not wrap from 1.3x.
// Pairs that were spread to the two ends now use SpreadWrap (UX-21): spread
// while they fit, wrapped when they do not. The client's name now wraps
// beside the score. Nothing is shrunk.
//
// Harness: the screens' own providers overridden with a check-in (as
// checkin_detail_test and coach_checkin_review_flow_test do), over a
// signed-in row-checking PostgREST (the review reads the signed-in uid).
// MOCKED.
// HOW TO SEE IT FAIL: checkin_detail_screen.dart and
// coach_checkin_review_screen.dart from cplus-run/mission17/before_copies/ux26/
// (failfirst/m17_ux26_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f4550';
const _coach = 'Alexandria-Josephine Okonkwo-Barrington';
const _client = 'Maximiliana Featherstonehaugh';

class _Svc implements WeeklyCheckinService {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

WeeklyCheckin _week(String coach) => WeeklyCheckin(
      id: 'w13',
      weekNumber: 13,
      weekStartDate: DateTime(2026, 8, 25),
      status: CheckinStatus.reviewed,
      responses: [
        CheckinResponse(questionId: 'energy', answer: 3),
        CheckinResponse(questionId: 'sleep_hours_avg', answer: 7.5),
        CheckinResponse(questionId: 'stress_level', answer: 4),
        CheckinResponse(
            questionId: 'notes',
            answer: 'Travel next week — hotel gym only, probably three '
                'sessions.'),
      ],
      feedback: CoachFeedback(
          message: 'Two sessions is fine; keep the protein up.',
          recommendations: const ['Walk 8k steps daily'],
          reviewedAt: DateTime(2026, 9, 1),
          coachName: coach),
      overallScore: 0.8,
      submittedAt: DateTime(2026, 8, 31, 9, 12),
    );

Map<String, dynamic> _row(String first, String last) => {
      'id': 'a',
      'week_number': 14,
      'status': 'submitted',
      'mood': 4,
      'stress_level': 3,
      'overall_score': 7.8,
      'notes': 'Hit every session but the long run; knee felt tight on '
          'Thursday.',
      'energy_level': 3,
      'sleep_hours_avg': 7.5,
      'submitted_at': DateTime.now().toUtc().toIso8601String(),
      'user_profiles': {'first_name': first, 'last_name': last},
    };

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  Future<void> frames(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openDetail(WidgetTester t, {String coach = _coach}) async {
    final week = _week(coach);
    await t.pumpWidget(ProviderScope(overrides: [
      selectedCheckinProvider.overrideWith((ref) => week),
      checkinHistoryProvider.overrideWith((ref) async => [week]),
    ], child: const MaterialApp(home: CheckinDetailScreen())));
    await frames(t);
  }

  Future<void> openReview(WidgetTester t,
      {String first = 'Maximiliana', String last = 'Featherstonehaugh'}) async {
    final row = _row(first, last);
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, __) => const CoachCheckinReviewScreen())
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(overrides: [
      coachSubmittedCheckinsProvider.overrideWith((ref) async => [row]),
      selectedCoachCheckinProvider.overrideWith((ref) => row),
      weeklyCheckinServiceProvider.overrideWithValue(_Svc()),
      currentUserDisplayNameProvider.overrideWithValue('Coach Nadia'),
    ], child: MaterialApp.router(routerConfig: router)));
    await frames(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  // Each screen, and a text that says it is shown with its content.
  final screens = <String, (Future<void> Function(WidgetTester), String)>{
    'Check-in detail': ((t) => openDetail(t), _coach),
    'Coach check-in review': ((t) => openReview(t), _client),
  };

  for (final MapEntry(key: name, value: (open, premise)) in screens.entries) {
    group(name, () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk', (t) async {
            final seen = recordOverflows();
            fitWindow(t, w, h * 4, s);
            await open(t);
            expect(find.text(premise), findsWidgets, reason: 'premise');
            expect(overflowsIn(t, seen, find.byType(MaterialApp)), isEmpty,
                reason: 'THE defect: a row overflowed');
            expectTextNotShrunk(t, find.byType(MaterialApp), s);
            // M17 · UX-51: and no text cut off by a fixed-size box.
            expectNoTextClipped(t, find.byType(MaterialApp));
            await close(t);
          });
        }
      }
    });
  }

  // Controls: at 1x on a wide phone (860 dp in the test font is about 430 dp
  // in a real one) everything sits where it did before.
  testWidgets(
      'control at 1x (860 dp): the detail\'s reply header and answers are '
      'spread to the two ends, as before', (t) async {
    fitWindow(t, 860, 844 * 4, 1.0);
    await openDetail(t, coach: 'Avery Stone');
    // The ListView's 20, and the cards' 1 dp border and 16 on each side.
    const right = 860 - 20 - 1 - 16;
    final name = t.getRect(find.text('Avery Stone'));
    final replied = t.getRect(find.text('Replied Tuesday'));
    expect(name.left, closeTo(20 + 1 + 16, 0.5));
    expect(replied.right, closeTo(right, 0.5));
    expect(replied.center.dy, closeTo(name.center.dy, 0.5));
    for (final (label, value) in [
      ('Energy', '3 of 5'),
      ('Sleep', '7.5 hours average'),
    ]) {
      final l = t.getRect(find.text(label));
      final v = t.getRect(find.text(value));
      expect(l.left, closeTo(20 + 1 + 16, 0.5), reason: label);
      expect(v.right, closeTo(right, 0.5), reason: value);
      expect(v.center.dy, closeTo(l.center.dy, 0.5), reason: value);
    }
    await close(t);
  });

  testWidgets(
      'control at 1x (860 dp): the review\'s client and score, and each '
      'summary row, are spread to the two ends, as before', (t) async {
    fitWindow(t, 860, 844 * 4, 1.0);
    await openReview(t, first: 'Jo', last: 'Park');
    final name = t.getRect(find.text('Jo Park'));
    final score = t.getRect(find.text('7.8'));
    expect(name.left, closeTo(20, 0.5));
    // The score's circle is 52 dp at the body's right edge (20 dp padding).
    expect(score.center.dx, closeTo(860 - 20 - 26, 0.5));
    // The summary card's 1 dp border and 16 inside the body's 20.
    const right = 860 - 20 - 1 - 16;
    for (final (label, value) in [
      ('Mood', 'Great'),
      ('Avg Sleep', '7.5 hrs'),
    ]) {
      final l = t.getRect(find.text(label));
      final v = t.getRect(find.text(value));
      expect(v.right, closeTo(right, 0.5), reason: value);
      expect(v.center.dy, closeTo(l.center.dy, 0.5), reason: value);
    }
    await close(t);
  });
}
