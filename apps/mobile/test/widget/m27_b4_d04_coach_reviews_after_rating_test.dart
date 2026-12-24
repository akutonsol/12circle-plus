import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/home/presentation/home_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · B4 · D-04 (MISSION26_LEDGER §3, from FOLLOW3): rating a coach
// did not read that coach's reviews again.
//
// `coachReviewsProvider(coachId)` (the marketplace's reviews sheet) is never
// disposed and nothing re-read it after "Rate Your Coach" stored a review: a
// member who had opened the sheet kept the reviews read before, without
// their own, until the app restarted, with or without an account switch.
// The dialog now re-reads it for the member who wrote the review, in that
// member's generation now (refreshForAccount), whether or not the dialog is
// still open.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// the dialog is opened as other tests open it (showRateCoachDialogForTest);
// the reviews page is a probe that shows what the provider holds (the screen
// that watches it is coach_marketplace_screen.dart).
// HOW TO SEE IT FAIL: home_screen.dart from
// cplus-run/mission27/implementations/B4_d03_d06/before/.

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

bool _reviewsRead(Sent s) => s.method == 'GET' && s.table == 'coach_reviews';
bool _upsert(Sent s) => s.method == 'POST' && s.table == 'coach_reviews';

void main() {
  final server = LandedServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['coach_reviews'] = [];
    server.tables['public_profiles'] = [];
  });
  tearDown(resetFailureSink);

  final pages = {
    'reviews': () => const _Reviews(),
    'rate': () => const _Rate(),
  };

  final ownReview = find.text('review: Great coach');
  int reviewReads(String who) =>
      server.log.where((s) => _reviewsRead(s) && s.who == who).length;

  /// What the server holds once A's review is stored.
  void stored() => server.tables['coach_reviews'] = [
        {
          'coach_id': _coach,
          'client_id': memberA,
          'rating': 5,
          'review_text': 'Great coach',
          'created_at': '2026-12-17T12:00:00Z',
        }
      ];

  /// A's reviews sheet read once (without A's review), then closed.
  Future<void> reviewsReadThenClosed(WidgetTester t) async {
    await mountLanded(t, pages);
    await openPage(t, 'reviews');
    expect(find.text('REVIEWS'), findsOneWidget, reason: 'premise');
    expect(ownReview, findsNothing, reason: 'premise: not rated yet');
    await closePage(t);
  }

  /// A opens Rate Your Coach, writes a review and taps Submit (held).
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

  testWidgets(
      'THE defect (no switch): a review is stored; the reviews opened again '
      "show it, read once more", (t) async {
    await reviewsReadThenClosed(t);
    final w = await submit(t);
    stored();
    final before = reviewReads(memberA);
    await releaseLanded(t, w);
    expect(find.text('Rate Your Coach'), findsNothing,
        reason: 'premise: the dialog closed on success');
    await closePage(t);
    await openPage(t, 'reviews');
    expect(ownReview, findsOneWidget,
        reason: 'THE defect (D-04): the reviews read before were kept');
    expect(reviewReads(memberA), before + 1);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'THE defect: A -> B -> A while the review is out, the reviews opened '
      'in the new generation: it is stored and they are read again once',
      (t) async {
    await mountLanded(t, pages);
    final w = await submit(t);
    await switchAwayAndBack(t);
    await openPage(t, 'reviews');
    expect(ownReview, findsNothing,
        reason: 'premise: read before the review was stored');
    final before = reviewReads(memberA);
    final ofB = reviewReads(memberB);
    stored();
    await releaseLanded(t, w);
    expect(reviewReads(memberA), before + 1);
    expect(ownReview, findsOneWidget,
        reason: 'THE defect (D-04): the open reviews kept what they read '
            'before the review was stored');
    expect(reviewReads(memberB), ofB, reason: 'nothing for B');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      "control: A -> B while the review is out, B's reviews open: nothing is "
      'read again, for A or for B', (t) async {
    await mountLanded(t, pages);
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

  testWidgets(
      'control: a review that failed is not followed by a read; the dialog '
      'says so', (t) async {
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
}
