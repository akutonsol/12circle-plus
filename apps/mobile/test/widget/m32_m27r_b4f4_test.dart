import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/presentation/exercise_review_screen.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:circle_fitness/features/home/presentation/home_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · M27R · B4-F4 (REVIEW_B4.md:149-157, FINDINGS_DISPOSITION row
// :62): approving an exercise (D-03) or rating a coach (D-04) re-read the
// cached list only on success.
//
// When the write's ANSWER is lost (the request went out and the connection
// dropped, timed out, or the client gave up: `isNetworkFailure`), the write
// may have landed. `globalApprovedExercisesProvider` and
// `coachReviewsProvider` are never disposed, so the list read before stayed
// on screen, without the published exercise or the stored review, until the
// app restarted. Now a lost answer is followed by a re-read too, so the list
// shows what the server holds. Nothing else changes: the failure is said in
// the same words, and a refusal the server answered (the existing D-03/D-04
// controls) still reads nothing.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope).
// A "lost answer" is the held write reaching the server (it is logged and
// answered there) and the client then getting `http.ClientException`.
// HOW TO SEE IT FAIL: exercise_review_screen.dart and home_screen.dart at
// c953e46 / 5037ec7 (logs eng_m27r_b4f4_before.*).

/// [LandedServer] that answers `custom_exercises` reads by their
/// `submission_status` (as m27_b4_d03_approved_library_test.dart does), and
/// loses the answer of every request [lose] accepts.
class _Server extends LandedServer {
  bool Function(Sent) lose = (_) => false;

  @override
  void reset() {
    super.reset();
    lose = (_) => false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final at = log.length;
    final answer = await _byStatus(request);
    if (log.length > at && lose(log[at])) {
      throw http.ClientException('Connection closed before full header was '
          'received', request.url);
    }
    return answer;
  }

  Future<http.StreamedResponse> _byStatus(http.BaseRequest request) {
    final status = request.url.queryParameters['submission_status'];
    final all = tables['custom_exercises'];
    if (request.method != 'GET' ||
        !request.url.path.endsWith('/custom_exercises') ||
        status == null ||
        !status.startsWith('eq.') ||
        all == null) {
      return super.send(request);
    }
    tables['custom_exercises'] = [
      for (final r in all)
        if (r['submission_status'] == status.substring(3)) r
    ];
    try {
      return super.send(request);
    } finally {
      tables['custom_exercises'] = all;
    }
  }
}

class _Library extends ConsumerWidget {
  const _Library();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final list = ref.watch(globalApprovedExercisesProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('LIBRARY')),
      body: list.when(
        data: (l) => ListView(children: [
          for (final e in l) Text('in the library: ${e.name}'),
        ]),
        loading: () => const Text('library loading'),
        error: (_, __) => const Text('library failed'),
      ),
    );
  }
}

const _coach = 'coach-1';

class _Reviews extends ConsumerWidget {
  const _Reviews();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final list = ref.watch(coachReviewsProvider(_coach));
    return Scaffold(
      appBar: AppBar(title: const Text('REVIEWS')),
      body: list.when(
        data: (l) => ListView(children: [
          for (final r in l) Text('review: ${r['review_text']}'),
        ]),
        loading: () => const Text('reviews loading'),
        error: (_, __) => const Text('reviews failed'),
      ),
    );
  }
}

class _Rate extends StatelessWidget {
  const _Rate();

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('RATE')),
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showRateCoachDialogForTest(context, _coach),
            child: const Text('Rate'),
          ),
        ),
      );
}

bool _approvedRead(Sent s) =>
    s.method == 'GET' &&
    s.table == 'custom_exercises' &&
    s.query.contains('submission_status=eq.approved');
bool _ex1Patch(Sent s) => s.method == 'PATCH' && s.query.contains('id=eq.ex-1');
bool _reviewsRead(Sent s) => s.method == 'GET' && s.table == 'coach_reviews';
bool _upsert(Sent s) => s.method == 'POST' && s.table == 'coach_reviews';

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  Map<String, Object?> exercise(String status) => {
        'id': 'ex-1',
        'name': 'Landmine Press',
        'submission_status': status,
        'visibility': status == 'approved' ? 'global' : 'private',
      };

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['custom_exercises'] = [exercise('pending')];
    server.tables['coach_reviews'] = [];
    server.tables['public_profiles'] = [];
  });
  tearDown(resetFailureSink);

  final pages = {
    'review': () => const ExerciseReviewScreen(),
    'library': () => const _Library(),
    'reviews': () => const _Reviews(),
    'rate': () => const _Rate(),
  };

  // ── D-03: approving an exercise ─────────────────────────────────────────
  group('B4-F4 · D-03 (exercise review → published library)', () {
    final inLibrary = find.text('in the library: Landmine Press');
    int approvedReads(String who) =>
        server.log.where((s) => _approvedRead(s) && s.who == who).length;

    Future<void> libraryReadThenClosed(WidgetTester t) async {
      await mountLanded(t, pages);
      await openPage(t, 'library');
      expect(find.text('LIBRARY'), findsOneWidget, reason: 'premise');
      expect(inLibrary, findsNothing, reason: 'premise: not published yet');
      await closePage(t);
    }

    Future<HeldWrite> moderate(WidgetTester t, String action) async {
      await openPage(t, 'review');
      expect(find.text('Landmine Press'), findsOneWidget, reason: 'premise');
      final w = holdA(server, 'PATCH', 'custom_exercises', where: _ex1Patch);
      await t.tap(find.text(action));
      await pumpUntil(t, () => w.out, what: 'the $action is out');
      return w;
    }

    bool approveFailed() => reported
        .any((f) => f.origin == 'CustomExerciseService.approveGlobalExercise');

    testWidgets(
        'THE defect: the approve landed but its answer was lost; the library '
        'opened again shows what the server holds, read once more',
        (t) async {
      await libraryReadThenClosed(t);
      server.lose = _ex1Patch;
      final w = await moderate(t, 'Approve');
      server.tables['custom_exercises'] = [exercise('approved')];
      final before = approvedReads(memberA);
      await releaseLanded(t, w);
      expect(approveFailed(), isTrue,
          reason: 'premise: the approve is reported as failed (lost answer)');
      expect(find.textContaining("Couldn't approve"), findsOneWidget,
          reason: 'premise: the admin is told it did not happen, as before '
              '(no unsaved row is shown as saved)');
      // (Nothing watches the library now: it is read when next opened.)
      await closePage(t);
      await openPage(t, 'library');
      expect(inLibrary, findsOneWidget,
          reason: 'THE defect (B4-F4): the library kept the list read before');
      expect(approvedReads(memberA), before + 1,
          reason: 'THE defect (B4-F4): no re-read after a lost answer');
      expect(t.takeException(), isNull);
      await unmountLanded(t);
    });

    testWidgets(
        'control: a lost answer that did NOT land (the server holds it '
        'pending): the library is read again and still shows nothing',
        (t) async {
      await libraryReadThenClosed(t);
      server.lose = _ex1Patch;
      final w = await moderate(t, 'Approve');
      final before = approvedReads(memberA);
      await releaseLanded(t, w);
      expect(approveFailed(), isTrue, reason: 'premise');
      await closePage(t);
      await openPage(t, 'library');
      expect(approvedReads(memberA), before + 1);
      expect(inLibrary, findsNothing,
          reason: "the server's truth: never shown as published");
      await unmountLanded(t);
    });

    testWidgets(
        'control: a refusal the server answered still reads nothing (the '
        'existing D-03 control)', (t) async {
      await libraryReadThenClosed(t);
      server.failing = _ex1Patch;
      final w = await moderate(t, 'Approve');
      final before = approvedReads(memberA);
      await releaseLanded(t, w);
      expect(approveFailed(), isTrue, reason: 'premise');
      await closePage(t);
      await openPage(t, 'library');
      expect(approvedReads(memberA), before);
      await unmountLanded(t);
    });

    testWidgets('control: a reject whose answer was lost does not read the '
        'library (a reject never publishes)', (t) async {
      await libraryReadThenClosed(t);
      server.lose = _ex1Patch;
      final w = await moderate(t, 'Reject');
      final before = approvedReads(memberA);
      await releaseLanded(t, w);
      expect(
          reported.any(
              (f) => f.origin == 'CustomExerciseService.rejectGlobalExercise'),
          isTrue,
          reason: 'premise: the reject failed');
      await closePage(t);
      await openPage(t, 'library');
      expect(approvedReads(memberA), before);
      await unmountLanded(t);
    });

    testWidgets(
        "control: A -> B while the approve is out, its answer lost, B's "
        'library open: nothing is read again, for A or for B', (t) async {
      await mountLanded(t, pages);
      server.lose = _ex1Patch;
      final w = await moderate(t, 'Approve');
      await switchTo(t, memberB);
      await openPage(t, 'library');
      final ofA = approvedReads(memberA);
      final ofB = approvedReads(memberB);
      server.tables['custom_exercises'] = [exercise('approved')];
      await releaseLanded(t, w);
      expect(approvedReads(memberA), ofA);
      expect(approvedReads(memberB), ofB);
      await unmountLanded(t);
    });
  });

  // ── D-04: rating a coach ────────────────────────────────────────────────
  group('B4-F4 · D-04 (Rate Your Coach → the coach reviews)', () {
    final ownReview = find.text('review: Great coach');
    int reviewReads(String who) =>
        server.log.where((s) => _reviewsRead(s) && s.who == who).length;

    void stored() => server.tables['coach_reviews'] = [
          {
            'coach_id': _coach,
            'client_id': memberA,
            'rating': 5,
            'review_text': 'Great coach',
            'created_at': '2026-12-17T12:00:00Z',
          }
        ];

    Future<void> reviewsReadThenClosed(WidgetTester t) async {
      await mountLanded(t, pages);
      await openPage(t, 'reviews');
      expect(find.text('REVIEWS'), findsOneWidget, reason: 'premise');
      expect(ownReview, findsNothing, reason: 'premise: not rated yet');
      await closePage(t);
    }

    Future<HeldWrite> submit(WidgetTester t) async {
      await openPage(t, 'rate');
      await t.tap(find.text('Rate'));
      await settleReal(t);
      expect(find.text('Rate Your Coach'), findsOneWidget, reason: 'premise');
      await t.enterText(find.byType(TextField), 'Great coach');
      await settleReal(t);
      final w = holdA(server, 'POST', 'coach_reviews');
      await t.tap(find.text('Submit'));
      await pumpUntil(t, () => w.out, what: 'the review is out');
      return w;
    }

    /// Cancels the dialog (still open with its failure) and leaves RATE.
    Future<void> leaveDialogAndRate(WidgetTester t) async {
      await t.tap(find.text('Cancel'));
      await settleReal(t);
      await t.pump(const Duration(seconds: 1));
      expect(find.text('Rate Your Coach'), findsNothing, reason: 'premise');
      await closePage(t);
    }

    testWidgets(
        'THE defect: the review was stored but its answer was lost; the '
        'reviews opened again show it, read once more', (t) async {
      await reviewsReadThenClosed(t);
      server.lose = _upsert;
      final w = await submit(t);
      stored();
      final before = reviewReads(memberA);
      await releaseLanded(t, w);
      expect(find.text(kReviewOfflineMessage), findsOneWidget,
          reason: 'premise: the dialog says it, in the same words as before');
      expect(find.text('Rate Your Coach'), findsOneWidget,
          reason: 'premise: the dialog stays (never said "submitted")');
      // (Nothing watches the reviews now: they are read when next opened.)
      await leaveDialogAndRate(t);
      await openPage(t, 'reviews');
      expect(ownReview, findsOneWidget,
          reason: 'THE defect (B4-F4): the reviews read before were kept');
      expect(reviewReads(memberA), before + 1,
          reason: 'THE defect (B4-F4): no re-read after a lost answer');
      expect(t.takeException(), isNull);
      await unmountLanded(t);
    });

    testWidgets(
        'control: a lost answer that did NOT store it: read again, and the '
        'reviews still show no review of A', (t) async {
      await reviewsReadThenClosed(t);
      server.lose = _upsert;
      final w = await submit(t);
      final before = reviewReads(memberA);
      await releaseLanded(t, w);
      expect(find.text(kReviewOfflineMessage), findsOneWidget,
          reason: 'premise');
      await leaveDialogAndRate(t);
      await openPage(t, 'reviews');
      expect(reviewReads(memberA), before + 1);
      expect(ownReview, findsNothing,
          reason: "the server's truth: an unsaved review is never shown");
      await unmountLanded(t);
    });

    testWidgets(
        'control: a refusal the server answered is not followed by a read '
        '(the existing D-04 control)', (t) async {
      await reviewsReadThenClosed(t);
      server.failing = _upsert;
      final w = await submit(t);
      final before = reviewReads(memberA);
      await releaseLanded(t, w);
      expect(find.text(kReviewFailedMessage), findsOneWidget,
          reason: 'premise: the review was not stored');
      expect(reviewReads(memberA), before);
      await unmountLanded(t);
    });

    testWidgets(
        "control: A -> B while the review is out, its answer lost, B's "
        'reviews open: nothing is read again, for A or for B', (t) async {
      await mountLanded(t, pages);
      server.lose = _upsert;
      final w = await submit(t);
      await switchTo(t, memberB);
      await openPage(t, 'reviews');
      final ofA = reviewReads(memberA);
      final ofB = reviewReads(memberB);
      stored();
      await releaseLanded(t, w);
      expect(reviewReads(memberA), ofA);
      expect(reviewReads(memberB), ofB);
      await unmountLanded(t);
    });
  });
}
