import 'dart:async';
import 'dart:io' show SocketException;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/observability/network_failure.dart'
    show isNetworkFailure;
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/goals/domain/goal_provider.dart'
    show goalsOfProvider;
import 'package:circle_fitness/features/goals/presentation/goals_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart'
    show couldntMessage;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/owned_rows_postgrest.dart';
import '../support/pump_until.dart';
import '../support/settled.dart';
import '../support/two_member_postgrest.dart';

// Mission 33 · PK-3 · survey items D3 and D4 (an LA-1 sibling, 8b1b53c).
//
// D3: "Mark achieved" / "Delete" re-read the goals only after a success. When
// the write committed but its answer was lost (`SocketException`), the goal
// stayed on screen as it was, and every retry then failed with "no row
// matched" -- until the member left /goals.
// D4: "Create Goal" re-read only on a save, so a goal that committed but lost
// its answer stayed off the list while the sheet said it couldn't save.
//
// Now a lost answer (isNetworkFailure) is followed by ONE re-read, behind the
// same account checks as after a success. A refusal the server answered reads
// nothing again. The copy is unchanged. The duplicate on a retried create is
// owner decision C.5 #4 and is not touched here.
//
// MOCKED: the fake PostgREST (OwnedRowsPostgrest) with a "lost after commit"
// mode added below; real screen, real service, real Supabase auth client.
// HOW TO SEE IT FAIL: goals_screen.dart at 4855354 (log eng_pk3_before.*).

/// [OwnedRowsPostgrest] where a request keyed in [lost] reaches the server,
/// is applied, and its answer never arrives.
class _LossyPostgrest extends OwnedRowsPostgrest {
  final lost = <String>{};

  @override
  void reset() {
    super.reset();
    lost.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final answer = await super.send(request);
    final key = '${request.method} ${request.url.path.split('/').last}:'
        '${TwoMemberPostgrest.who(request)}';
    if (lost.contains(key)) {
      throw const SocketException('Connection reset by peer');
    }
    return answer;
  }
}

Map<String, Object?> _goal(String id, String uid, String title) => {
      'id': id, 'client_id': uid, 'title': title, 'type': 'performance',
      'start_value': 80, 'target_value': 100, 'current_value': 90,
      'unit': 'kg', 'status': 'active', 'created_at': '2026-11-01T10:00:00Z',
    };

void main() {
  final server = _LossyPostgrest();
  final reported = <AppFailure>[];
  late ProviderContainer c;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    server.rows['goals'] = [
      _goal('g-a', memberA, 'Bench 100 kg'),
      _goal('g-b', memberB, 'Row 2k'),
    ];
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
    c = ProviderContainer();
  });

  tearDown(() {
    c.dispose();
    resetFailureSink();
  });

  int reads(String uid) => server.log
      .where((a) => a.method == 'GET' && a.table == 'goals' && a.who == uid)
      .length;
  List<Asked> writes() => server.writes('goals');
  Iterable<String> origins() => reported.map((f) => f.origin);
  Finder text(String s) => find.text(s);
  const lostError = SocketException('Connection reset by peer');

  Future<void> settle(WidgetTester tester) => settledFrames(tester, server,
      step: const Duration(milliseconds: 50));
  Future<void> noFrame(WidgetTester tester) => settledNoFrame(tester, server);

  Future<void> show(WidgetTester tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1000, 2200);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: GoalsScreen())));
    await settle(tester);
  }

  Future<void> become(WidgetTester tester, String uid) async {
    await tester.runAsync(() => signInAs(uid));
    await pumpUntil(tester, () => c.read(currentUserProvider)?.id == uid,
        what: 'the account to change');
    await settle(tester);
  }

  Future<void> done(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  }

  Future<void> frames(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> choose(WidgetTester tester, String item) async {
    await tester.tap(find.byIcon(Icons.more_horiz).first);
    await frames(tester);
    await tester.tap(text(item));
    await frames(tester);
  }

  Future<void> openNew(WidgetTester tester, String title) async {
    await tester.tap(text('New Goal'));
    await frames(tester);
    await tester.enterText(find.byType(TextField).first, title);
    await tester.pump();
  }

  group('D3 · Mark achieved / Delete', () {
    for (final (item, method, verb) in [
      ('Mark achieved', 'PATCH', 'update your goal'),
      ('Delete', 'DELETE', 'delete your goal'),
    ]) {
      testWidgets('"$item" whose answer was lost after it committed: the goals '
          'are read again, once, and the copy is unchanged', (tester) async {
        server.lost.add('$method goals:$memberA');
        await show(tester);
        expect(text('Bench 100 kg'), findsOneWidget, reason: 'premise');
        final before = reads(memberA);
        await choose(tester, item);
        await settle(tester);
        expect(writes().map((w) => w.who), [memberA], reason: 'premise');
        expect(reported.map((f) => f.origin), contains('GoalsScreen.'
            '${item == 'Delete' ? 'delete' : 'complete'}'),
            reason: 'premise: recorded as failed');
        expect(reads(memberA) - before, 1,
            reason: 'THE defect (D3): no re-read after a lost answer');
        expect(text(couldntMessage(verb, lostError)), findsOneWidget,
            reason: 'the copy is the one it was');
        if (item == 'Delete') {
          expect(text('Bench 100 kg'), findsNothing,
              reason: 'what the server holds: the goal is gone');
        } else {
          expect(text('Achieved 🎉'), findsOneWidget,
              reason: 'what the server holds: the goal is achieved');
        }
        expect(reads(memberB), 0, reason: 'nothing as anybody else');
        await done(tester);
      });

      testWidgets('control: "$item" refused by the server reads nothing again',
          (tester) async {
        server.fails.add('$method goals:$memberA');
        await show(tester);
        final before = reads(memberA);
        await choose(tester, item);
        await settle(tester);
        expect(writes(), hasLength(1), reason: 'premise');
        expect(find.textContaining("Couldn't"), findsOneWidget,
            reason: 'premise: said');
        expect(reads(memberA), before,
            reason: 'an answered refusal is not a lost answer');
        await done(tester);
      });

      testWidgets('control: "$item" saved reads again once, as before',
          (tester) async {
        await show(tester);
        final before = reads(memberA);
        await choose(tester, item);
        await settle(tester);
        expect(reads(memberA) - before, 1);
        expect(find.textContaining("Couldn't"), findsNothing);
        await done(tester);
      });

      testWidgets('"$item" lost while B signed in, no frame since: nothing is '
          'read as A, nor as B by this write, and B is told nothing',
          (tester) async {
        final hold = server.holds['$method goals:$memberA'] = Completer<void>();
        server.lost.add('$method goals:$memberA');
        await show(tester);
        await choose(tester, item);
        await settle(tester);
        expect(writes(), hasLength(1), reason: 'premise: in flight');
        final asA = reads(memberA);
        await tester.runAsync(() => signInAs(memberB));
        hold.complete();
        await noFrame(tester);
        expect(reads(memberA), asA, reason: "no re-read of A's goals as A");
        await settle(tester);
        expect(reads(memberA), asA);
        expect(reads(memberB), 1, reason: "B's own first read, nothing more");
        expect(find.textContaining("Couldn't"), findsNothing);
        expect(text('Row 2k'), findsOneWidget);
        // Fix round 1 (lead's mutant PK3-M8: a second, UNCHECKED
        // invalidate of goalsOfProvider(A) after a microtask). It sends no
        // GET (the provider refuses before the request), but A's provider,
        // still watched until the first frame, is rebuilt with B signed in
        // and records its refusal. See the control below.
        expect(origins(), isNot(contains('goalsOfProvider')),
            reason: "PK3-M8: A's goals were invalidated, unchecked, while B "
                'was signed in');
        await done(tester);
      });

      testWidgets('"$item" lost after B is on screen: B\'s list is not read '
          'again for A\'s write', (tester) async {
        final hold = server.holds['$method goals:$memberA'] = Completer<void>();
        server.lost.add('$method goals:$memberA');
        await show(tester);
        await choose(tester, item);
        await settle(tester);
        final asA = reads(memberA);
        await become(tester, memberB);
        final asB = reads(memberB);
        expect(asB, 1, reason: "premise: B's own read");
        hold.complete();
        await settle(tester);
        expect(reads(memberB), asB,
            reason: "the re-read must not go out as another account");
        expect(reads(memberA), asA);
        expect(find.textContaining("Couldn't"), findsNothing);
        await done(tester);
      });
    }
  });

  group('D4 · Create Goal', () {
    testWidgets('a create whose answer was lost after it committed: the goals '
        'are read again, once; the sheet still says it could not save',
        (tester) async {
      server.lost.add('POST goals:$memberA');
      await show(tester);
      final before = reads(memberA);
      await openNew(tester, 'Squat 140');
      await tester.tap(text('Create Goal'));
      await settle(tester);
      expect(writes().map((w) => w.who), [memberA], reason: 'premise');
      expect(server.rows['goals']!.where((r) => r['title'] == 'Squat 140'),
          hasLength(1), reason: 'premise: committed');
      expect(reads(memberA) - before, 1,
          reason: 'THE defect (D4): no re-read after a lost answer');
      expect(text(couldntMessage('save your goal', lostError)), findsOneWidget,
          reason: 'the copy is the one it was, in the sheet');
      expect(find.byType(BottomSheet), findsOneWidget,
          reason: 'what was typed is kept');
      expect(writes(), hasLength(1), reason: 'no retry is made for them');
      await done(tester);
    });

    testWidgets('control: a create refused by the server reads nothing again',
        (tester) async {
      server.fails.add('POST goals:$memberA');
      await show(tester);
      final before = reads(memberA);
      await openNew(tester, 'Squat 140');
      await tester.tap(text('Create Goal'));
      await settle(tester);
      expect(writes(), hasLength(1), reason: 'premise');
      expect(find.textContaining("Couldn't save your goal"), findsOneWidget);
      expect(reads(memberA), before,
          reason: 'an answered refusal is not a lost answer');
      await done(tester);
    });

    testWidgets('a create lost while B signed in, no frame since: nothing is '
        'read as A, nor again as B', (tester) async {
      final hold = server.holds['POST goals:$memberA'] = Completer<void>();
      server.lost.add('POST goals:$memberA');
      await show(tester);
      await openNew(tester, 'Private aim');
      await tester.tap(text('Create Goal'));
      await settle(tester);
      expect(writes(), hasLength(1), reason: 'premise: in flight');
      final asA = reads(memberA);
      await tester.runAsync(() => signInAs(memberB));
      hold.complete();
      await noFrame(tester);
      expect(reads(memberA), asA);
      await settle(tester);
      expect(reads(memberA), asA);
      expect(reads(memberB), 1, reason: "B's own first read, nothing more");
      expect(find.textContaining("Couldn't"), findsNothing);
      expect(find.textContaining('Private aim'), findsNothing);
      await done(tester);
    });

    testWidgets('a create lost after B is on screen: B\'s list is not read '
        'again for A\'s write', (tester) async {
      final hold = server.holds['POST goals:$memberA'] = Completer<void>();
      server.lost.add('POST goals:$memberA');
      await show(tester);
      await openNew(tester, 'Private aim');
      await tester.tap(text('Create Goal'));
      await settle(tester);
      final asA = reads(memberA);
      await become(tester, memberB);
      final asB = reads(memberB);
      hold.complete();
      await settle(tester);
      expect(reads(memberB), asB,
          reason: 'the re-read must not go out as another account');
      expect(reads(memberA), asA);
      expect(find.textContaining("Couldn't"), findsNothing);
      await done(tester);
    });
  });

  // Fix round 1 · negative control for the PK3-M8 assertion above (no lib
  // change: the unchecked invalidate is made by the test, in the same window
  // the mutant's lands in — B signed in, no frame since, before the first).
  // It shows the assertion can fail: such an invalidate is recorded as
  // 'goalsOfProvider', and sends nothing.
  testWidgets('control: an unchecked invalidate of A\'s goals while B is '
      'signed in, no frame since, is recorded as goalsOfProvider',
      (tester) async {
    await show(tester);
    final asA = reads(memberA);
    await tester.runAsync(() => signInAs(memberB));
    await noFrame(tester);
    expect(origins(), isNot(contains('goalsOfProvider')), reason: 'premise');
    c.invalidate(goalsOfProvider(memberA));
    await noFrame(tester);
    await settle(tester);
    expect(origins(), contains('goalsOfProvider'),
        reason: 'the window the PK3-M8 assertion watches is reachable');
    expect(reads(memberA), asA, reason: 'and nothing is sent as A');
    await done(tester);
  });

  test('premise: the lost answer is what isNetworkFailure calls the connection',
      () async {
    expect(Supabase.instance.client, isNotNull);
    expect(couldntMessage('x', lostError), contains('connection'));
    // M34 · EC · QA-A #6: the name's claim, asserted. The lost answer these
    // tests use IS a network failure (it takes the one re-read) ...
    expect(isNetworkFailure(lostError), isTrue,
        reason: 'the lost answer is what isNetworkFailure calls the connection');
    // ... and the refusal they use (`server.fails`: the server's 500 XX000,
    // as the client really receives it) is NOT (it reads nothing again).
    server.fails.add('GET goals:$memberA');
    Object? refusal;
    try {
      await Supabase.instance.client.from('goals').select();
    } catch (e) {
      refusal = e;
    }
    expect(refusal, isA<PostgrestException>(),
        reason: 'premise: the refusal is the server\'s answer');
    expect(isNetworkFailure(refusal), isFalse,
        reason: 'an answered refusal is not a lost answer');
  });
}
