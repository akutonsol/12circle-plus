import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/presentation/exercise_review_screen.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · B4 · D-03 (MISSION26_LEDGER §3, from FOLLOW3): approving an
// exercise did not read the published library again.
//
// `globalApprovedExercisesProvider` (what the Exercise Database and the
// workout exercise library show) is never disposed and nothing re-read it
// after an approve: the admin's library kept the list read before, without
// the exercise just published, until the app restarted, with or without an
// account switch. The review screen now re-reads it for the account that
// approved, in that account's generation now (refreshForAccount), whether or
// not the screen is still there.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// the library page is a probe that shows what the provider holds (the
// screens that watch it are exercise_database_screen.dart and
// workout/presentation/exercise_library_screen.dart).
// HOW TO SEE IT FAIL: exercise_review_screen.dart from
// cplus-run/mission27/implementations/B4_d03_d06/before/.

/// [LandedServer] that answers `custom_exercises` reads by their
/// `submission_status` (the queue reads the pending ones, the library the
/// approved ones).
class _Server extends LandedServer {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final status = request.url.queryParameters['submission_status'];
    final all = tables['custom_exercises'];
    if (request.method != 'GET' ||
        !request.url.path.endsWith('/custom_exercises') ||
        status == null ||
        !status.startsWith('eq.') ||
        all == null) {
      return super.send(request);
    }
    // The answer is computed as the request arrives (synchronously).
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

bool _approvedRead(Sent s) =>
    s.method == 'GET' &&
    s.table == 'custom_exercises' &&
    s.query.contains('submission_status=eq.approved');

bool _ex1(Sent s) => s.query.contains('id=eq.ex-1');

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
  });
  tearDown(resetFailureSink);

  final pages = {
    'review': () => const ExerciseReviewScreen(),
    'library': () => const _Library(),
  };

  final inLibrary = find.text('in the library: Landmine Press');
  int approvedReads(String who) =>
      server.log.where((s) => _approvedRead(s) && s.who == who).length;

  /// A's library read once (without the exercise), then closed.
  Future<void> libraryReadThenClosed(WidgetTester t) async {
    await mountLanded(t, pages);
    await openPage(t, 'library');
    expect(find.text('LIBRARY'), findsOneWidget, reason: 'premise');
    expect(inLibrary, findsNothing, reason: 'premise: not published yet');
    await closePage(t);
  }

  /// A taps [action] on the queue; the update is held.
  Future<HeldWrite> moderate(WidgetTester t, String action) async {
    await openPage(t, 'review');
    expect(find.text('Landmine Press'), findsOneWidget, reason: 'premise');
    final w = holdA(server, 'PATCH', 'custom_exercises', where: _ex1);
    await t.tap(find.text(action));
    await pumpUntil(t, () => w.out, what: 'the $action is out');
    return w;
  }

  testWidgets(
      'THE defect (no switch): an approve lands; the library opened again '
      'shows the published exercise, read once more', (t) async {
    await libraryReadThenClosed(t);
    final w = await moderate(t, 'Approve');
    server.tables['custom_exercises'] = [exercise('approved')];
    final before = approvedReads(memberA);
    await releaseLanded(t, w);
    await closePage(t);
    await openPage(t, 'library');
    expect(inLibrary, findsOneWidget,
        reason: 'THE defect (D-03): the library kept the list read before');
    expect(approvedReads(memberA), before + 1);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'THE defect: A -> B -> A while the approve is out, the library opened '
      'in the new generation: it lands and the library reads again once',
      (t) async {
    await mountLanded(t, pages);
    final w = await moderate(t, 'Approve');
    await switchAwayAndBack(t);
    await openPage(t, 'library');
    expect(inLibrary, findsNothing,
        reason: 'premise: read before the approve landed');
    final before = approvedReads(memberA);
    final ofB = approvedReads(memberB);
    server.tables['custom_exercises'] = [exercise('approved')];
    await releaseLanded(t, w);
    expect(approvedReads(memberA), before + 1);
    expect(inLibrary, findsOneWidget,
        reason: 'THE defect (D-03): the open library kept the list read '
            'before the approve landed');
    expect(approvedReads(memberB), ofB, reason: 'nothing for B');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      "control: A -> B while the approve is out, B's library open: nothing "
      'is read again, for A or for B', (t) async {
    await mountLanded(t, pages);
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

  testWidgets('control: a reject does not read the library again', (t) async {
    await libraryReadThenClosed(t);
    final w = await moderate(t, 'Reject');
    server.tables['custom_exercises'] = [exercise('rejected')];
    final before = approvedReads(memberA);
    await releaseLanded(t, w);
    await closePage(t);
    await openPage(t, 'library');
    expect(approvedReads(memberA), before);
    expect(inLibrary, findsNothing);
    await unmountLanded(t);
  });

  testWidgets('control: an approve that failed does not read the library again',
      (t) async {
    await libraryReadThenClosed(t);
    server.failing = (s) => s.method == 'PATCH' && _ex1(s);
    final w = await moderate(t, 'Approve');
    final before = approvedReads(memberA);
    await releaseLanded(t, w);
    expect(reported.map((f) => f.origin),
        contains('CustomExerciseService.approveGlobalExercise'),
        reason: 'premise: the approve failed');
    await closePage(t);
    await openPage(t, 'library');
    expect(approvedReads(memberA), before);
    await unmountLanded(t);
  });
}
