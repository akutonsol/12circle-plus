import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/action_items/domain/action_item_provider.dart';
import 'package:circle_fitness/features/action_items/presentation/assign_action_item_sheet.dart';
import 'package:circle_fitness/features/coach_notes/presentation/coach_notes_sheet.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/create_exercise_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · B7 · item J (REVIEW_B5 B5-F2; the D-25 test limit). The A -> B
// controls of m26_w1_tri04_coach_sheet_refresh_follows_account_test.dart
// (:266 Assign, :385 notes add, :408 notes delete, :531 Create Exercise Save
// and Submit) assert "nothing is read again" after `_settleAfter`: 80 ms of
// fake time a round, at least 5 still rounds, so about 0.4 s. A wrong-account
// refresh held on a timer of about 0.4 s to 6.4 s fires after the
// assertions (unmountAll then pumps 6 s), and the control passes.
//
// Here each control is replayed with the same steps and the same assertion
// (the two notes controls with B's own notes sheet open for the client, so a
// refresh made for B reads something), then the fake clock is moved past every timer up to ten minutes (the real
// event loop turning between steps; `_passEveryTimer`, as
// m27_b5_d25_cycle_lands_long_timer_test.dart), and the same exact counts are
// asserted again. The M26 file is not changed.
//
// MOCKED: as the M26 file (support/coach_tools_server.dart; real auth for A
// and B; the library lists overridden with counting reads on every
// generation's container).
// HOW TO SEE IT FAIL: the `j_*_wrong_refresh_after_2s` mutants (B7
// logs/mut_j_*.log): each site also refreshes, 2 s later, the account signed
// in then (B). The M26 file passes them (blind); this file fails them.

const _client = 'client-1';

/// [CoachToolsServer] that also knows which requests are still out (and
/// whether the test holds each on purpose) and which have been answered.
/// (As in the M26 file.)
class _Tracked extends CoachToolsServer {
  final _out = <(Sent, Completer<void>?)>[];
  final answered = <Sent>[];

  bool get idle => _out.every((e) => e.$2 != null && !e.$2!.isCompleted);

  @override
  void reset() {
    super.reset();
    _out.clear();
    answered.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.startsWith('/auth/v1/')) return super.send(request);
    final at = log.length;
    final answer = super.send(request);
    final sent = log[at];
    Completer<void>? hold;
    for (final (match, c) in held) {
      if (match(sent)) {
        hold = c;
        break;
      }
    }
    final entry = (sent, hold);
    _out.add(entry);
    try {
      return await answer;
    } finally {
      _out.remove(entry);
      answered.add(sent);
    }
  }
}

/// As the M26 file's: until the write [match] names has been answered,
/// [also] holds, nothing is out (or only what the test holds), and five
/// rounds in a row brought no new request and no change in [activity].
Future<void> _settleAfter(
  WidgetTester t,
  _Tracked server,
  bool Function(Sent) match, {
  bool Function()? also,
  int Function()? activity,
}) async {
  final clock = Stopwatch()..start();
  var still = 0;
  var seen = -1;
  while (still < 5) {
    if (clock.elapsed > const Duration(seconds: 30)) {
      fail('Not settled after 30 s: the write answered: '
          '${server.answered.any(match)}; the record: ${also?.call()}; '
          'idle: ${server.idle}.');
    }
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await t.pump(const Duration(milliseconds: 80));
    final now = server.log.length + (activity?.call() ?? 0);
    still = server.answered.any(match) &&
            (also?.call() ?? true) &&
            server.idle &&
            now == seen
        ? still + 1
        : 0;
    seen = now;
  }
}

/// B5-F2: the fake clock moved past every timer up to ten minutes (1 s steps,
/// then 10 s, then 1 min), the real event loop turning between steps, then
/// settled again (as m27_b5_d25_cycle_lands_long_timer_test.dart).
Future<void> _passEveryTimer(
  WidgetTester t,
  _Tracked server,
  bool Function(Sent) match, {
  int Function()? activity,
}) async {
  for (final (step, n) in const [
    (Duration(seconds: 1), 10),
    (Duration(seconds: 10), 5),
    (Duration(minutes: 1), 9),
  ]) {
    for (var i = 0; i < n; i++) {
      await t.pump(step);
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
    }
  }
  await _settleAfter(t, server, match, activity: activity);
}

void main() {
  final server = _Tracked();
  final reported = <AppFailure>[];
  final lists = <String, int>{};

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    lists.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'coach'},
    ];
  });
  tearDown(resetFailureSink);

  int listReads(String which) => lists[which] ?? 0;

  bool Function() stopped(String origin) => () => reported.any((f) =>
      f.origin == origin &&
      f.error is StateError &&
      '${f.error}'.contains('the signed-in account changed'));

  final overrides = <Override>[
    myExercisesProvider.overrideWith((ref) async {
      lists['mine'] = listReads('mine') + 1;
      return const <ExerciseDetail>[];
    }),
    globalApprovedExercisesProvider.overrideWith((ref) async {
      lists['global'] = listReads('global') + 1;
      return const <ExerciseDetail>[];
    }),
  ];

  Future<void> mount(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2600);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(AccountScope(overrides: overrides, child: const _App()));
    await settleReal(t);
  }

  Iterable<Sent> gets(String table, String who) => server.log
      .where((s) => s.method == 'GET' && s.table == table && s.who == who);

  group('Assign Action Item (_save), tri04 :266', () {
    bool assignWrite(Sent s) => s.table == 'action_items' && s.isWrite;

    testWidgets(
        'control: A -> B while it is out, then it lands: nothing is read '
        'again, for B or as A, also once every timer up to ten minutes has '
        'run', (t) async {
      await mount(t);
      await t.tap(find.text('open assign'));
      await settleReal(t);
      await t.tap(find.text('📸 Upload Progress Photos'));
      await t.pump();
      final hold = server.hold(assignWrite);
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      await t.tap(find
          .ancestor(
              of: find.text('Assign Action Item').last,
              matching: find.bySubtype<ButtonStyleButton>())
          .first);
      await pumpUntil(t, () => server.writes.isNotEmpty,
          what: 'the assignment is out');
      expect(server.writes.single.who, memberA, reason: 'premise: as A');
      await switchTo(t, memberB);
      final readsOfB = gets('action_items', memberB).length;
      final readsOfA = gets('action_items', memberA).length;
      server.tables['action_items'] = [
        {
          'id': 'ai-1',
          'client_id': _client,
          'coach_id': memberA,
          'title': 'Upload Progress Photos',
          'status': 'pending',
        },
      ];
      hold.complete();
      await _settleAfter(t, server, assignWrite,
          also: stopped('AssignActionItemSheet._save'));
      expect(gets('action_items', memberB).length, readsOfB,
          reason: 'as the M26 control asserts');
      expect(gets('action_items', memberA).length, readsOfA);

      await _passEveryTimer(t, server, assignWrite);
      expect(gets('action_items', memberB).length, readsOfB,
          reason: 'B5-F2: nothing is read again for B, however late');
      expect(gets('action_items', memberA).length, readsOfA);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });

  group('Private Notes, tri04 :385 and :408', () {
    const note = {
      'id': 'n-1',
      'client_id': _client,
      'coach_id': memberA,
      'body': 'Knee is better',
      'tag': 'general',
      'created_at': '2026-12-10T10:00:00Z',
    };
    bool noteWrite(Sent s) => s.table == 'coach_notes' && s.isWrite;

    Future<void> openNotes(WidgetTester t) async {
      await t.tap(find.text('open notes'));
      await settleReal(t);
    }

    List<int> reads() => [
          gets('coach_notes', memberA).length,
          gets('coach_notes', memberB).length
        ];

    testWidgets(
        'control (add): A -> B while it is out, B opens the notes, then it '
        'lands: nothing is read again, also once every timer up to ten '
        'minutes has run', (t) async {
      await mount(t);
      await openNotes(t);
      await t.enterText(find.byType(TextField), 'Knee is better');
      final hold = server.hold(noteWrite);
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      await t.tap(find.byIcon(Icons.send));
      await pumpUntil(t, () => server.writes.isNotEmpty,
          what: 'the note is out');
      expect(server.writes.single.who, memberA, reason: 'premise: as A');
      await switchTo(t, memberB);
      // B7: B has the client's notes open, so a refresh made for B is a read
      // that can be seen (with nothing of B's listening, it reads nothing).
      await openNotes(t);
      final before = reads();
      expect(before.last, greaterThan(0), reason: 'premise: B read them');
      server.tables['coach_notes'] = [note];
      hold.complete();
      await _settleAfter(t, server, noteWrite);
      expect(reads(), before, reason: 'as the M26 control asserts');

      await _passEveryTimer(t, server, noteWrite);
      expect(reads(), before,
          reason: 'B5-F2: nothing is read again, however late');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control (delete): A -> B while it is out, B opens the notes, then '
        'it lands: nothing is read again, also once every timer up to ten '
        'minutes has run', (t) async {
      server.tables['coach_notes'] = [note];
      await mount(t);
      await openNotes(t);
      expect(find.text('Knee is better'), findsOneWidget, reason: 'premise');
      final hold = server.hold(noteWrite);
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      await t.tap(find.byIcon(Icons.close));
      await pumpUntil(t, () => server.writes.isNotEmpty,
          what: 'the delete is out');
      expect(server.writes.single.method, 'DELETE', reason: 'premise');
      await switchTo(t, memberB);
      await openNotes(t); // B7: as in the add control
      final before = reads();
      expect(before.last, greaterThan(0), reason: 'premise: B read them');
      server.tables['coach_notes'] = [];
      hold.complete();
      await _settleAfter(t, server, noteWrite,
          also: stopped('CoachNotesSheet.delete'));
      expect(reads(), before, reason: 'as the M26 control asserts');

      await _passEveryTimer(t, server, noteWrite);
      expect(reads(), before,
          reason: 'B5-F2: nothing is read again, however late');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });

  group('Create Exercise, tri04 :531', () {
    final name = find.widgetWithText(TextFormField, 'Exercise Name *');

    Future<void> openAndType(WidgetTester t) async {
      await mount(t);
      await t.tap(find.text('open create'));
      await settleReal(t);
      await t.enterText(name, 'A goblet squat');
      await t.pump();
    }

    VoidCallback saveTap(WidgetTester t) => t
        .widget<GestureDetector>(find
            .ancestor(
                of: find.text('Save'), matching: find.byType(GestureDetector))
            .first)
        .onTap!;

    Future<Completer<void>> saveHeld(WidgetTester t) async {
      await openAndType(t);
      final hold = server.hold((s) => s.table == 'sync_exercise_relations');
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      saveTap(t)();
      await pumpUntil(t, () => server.to('sync_exercise_relations').isNotEmpty,
          what: 'the save is at its last step');
      expect(server.writesBy(memberB), isEmpty, reason: 'premise');
      return hold;
    }

    Future<Completer<void>> submitHeld(WidgetTester t) async {
      await openAndType(t);
      saveTap(t)();
      await settleReal(t);
      expect(find.text('Submit to Global Library'), findsOneWidget,
          reason: 'premise: Exercise Saved!');
      final hold = server
          .hold((s) => s.table == 'custom_exercises' && s.method == 'PATCH');
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      await t.tap(find.text('Submit to Global Library'));
      await pumpUntil(
          t,
          () => server.writes
              .any((s) => s.table == 'custom_exercises' && s.method == 'PATCH'),
          what: 'the submission is out');
      return hold;
    }

    for (final (site, held, write) in [
      ('Save', saveHeld, (Sent s) => s.table == 'sync_exercise_relations'),
      (
        'Submit to Global Library',
        submitHeld,
        (Sent s) => s.table == 'custom_exercises' && s.method == 'PATCH'
      ),
    ]) {
      testWidgets(
          'control: $site, A -> B while it is out, then it lands: nothing is '
          'read again for B, also once every timer up to ten minutes has run',
          (t) async {
        final hold = await held(t);
        await switchTo(t, memberB);
        final mine = listReads('mine'), global = listReads('global');
        int activity() => listReads('mine') + listReads('global');
        hold.complete();
        await _settleAfter(t, server, write, activity: activity);
        expect([listReads('mine'), listReads('global')], [mine, global],
            reason: 'as the M26 control asserts');

        await _passEveryTimer(t, server, write, activity: activity);
        expect([listReads('mine'), listReads('global')], [mine, global],
            reason: 'B5-F2: nothing is read again for B, however late');
        expect(t.takeException(), isNull);
        await unmountAll(t);
      });
    }
  });
}

/// The coach's base page (as the M26 file's).
class _App extends StatefulWidget {
  const _App();
  @override
  State<_App> createState() => _AppState();
}

class _AppState extends State<_App> {
  late final GoRouter _router = GoRouter(routes: [
    GoRoute(
        path: '/',
        builder: (_, __) => Scaffold(body: Consumer(builder: (context, ref, _) {
              final items = ref.watch(clientActionItemsProvider(_client));
              final done = ref.watch(actionCompletionProvider(_client));
              ref.watch(myExercisesProvider);
              ref.watch(globalApprovedExercisesProvider);
              return Column(children: [
                Text('BASE items=${items.valueOrNull?.length} '
                    'assigned=${done.valueOrNull?.assigned}'),
                TextButton(
                    onPressed: () =>
                        showAssignActionItemSheet(context, ref, _client),
                    child: const Text('open assign')),
                TextButton(
                    onPressed: () => showCoachNotesSheet(
                        context, ref, _client, 'Alma Stone'),
                    child: const Text('open notes')),
                TextButton(
                    onPressed: () => context.push('/create'),
                    child: const Text('open create')),
              ]);
            }))),
    GoRoute(path: '/create', builder: (_, __) => const CreateExerciseScreen()),
  ]);

  @override
  void dispose() {
    _router.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      MaterialApp.router(routerConfig: _router);
}
