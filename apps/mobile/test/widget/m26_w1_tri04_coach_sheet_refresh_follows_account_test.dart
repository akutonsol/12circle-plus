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

// Mission 26 · W1 · M26-TRI-04 (TRIAGE_M26 §5; the M25-SEC-04 / FIX5 class),
// the coach-tool sites of batch B6: a refresh after a write was made through
// the screen's own `ref`, and only `if (mounted)`. AccountScope gives every
// account generation its own container and unmounts the old one at a switch.
// After A -> B -> A while the write was out, A is signed in again but the
// sheet or screen that started the write is gone: the refresh was skipped,
// and what A's NEW generation had read before the write landed stayed until
// a reload. Nothing crossed accounts.
//
// Each site now takes its container before the write's first await and
// refreshes through `refreshForAccount(container, owner, …)`
// (account_scope.dart): the container A's generation holds NOW, and nothing
// when A is not signed in. Driven here under the REAL AccountScope and the
// real auth client:
//  * Assign Action Item (assign_action_item_sheet.dart `_save`): the client's
//    action items and completion (no lib screen draws them today; the
//    provider's own comment says so, so the base page here draws them as one
//    would);
//  * Private Notes, add (coach_notes_sheet.dart `_add`, a site TRIAGE_M26 did
//    not list) and delete (`onDelete`): the notes A reopened during the wait;
//  * Create Exercise, Save (create_exercise_screen.dart `_save`) and "Submit
//    to Global Library" (`_showSuccess`): the two library lists.
// Each has the A -> B control (nothing is refreshed for B) and a no-switch
// control (refreshed, as before).
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; the write
// is held); the two library lists are overridden with counting reads on
// every generation's container (AccountScope.overrides), as FIX5's test does.
// HOW TO SEE IT FAIL: the three lib files from
// cplus-run/mission26/impl/W1/before/ (logs/TRI04_before.log).
// M26 · W5 · REVIEW_W1 F7: each A -> B control asserts "nothing is read
// again" once the released write HAS been answered, after the stoppedFor
// record its continuation makes (Assign, delete), and once nothing more comes
// ([_settleAfter]), not after a fixed budget. No expected value changed.

const _client = 'client-1';

/// M26 · W5 · REVIEW_W1 F7: [CoachToolsServer] that also knows which
/// requests are still out (and whether the test holds each on purpose) and
/// which have been answered, that is, handed back to the client.
class _Tracked extends CoachToolsServer {
  final _out = <(Sent, Completer<void>?)>[];
  final answered = <Sent>[];

  /// Every request answered, or held by a hold the test has not released.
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
    // CoachToolsServer logs the request and takes its hold (the first match)
    // before its first await.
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

/// M26 · W5 · REVIEW_W1 F7: what an A -> B control's "nothing is read again"
/// is asserted after, once the held write is released. Was: [settleReal]
/// alone (5 rounds of 5 ms of real time and an 80 ms frame), with no sign that
/// the write's continuation had run. Now: the same rounds, as many as it
/// takes, until the write [match] names HAS been answered, [also] holds (the
/// `stoppedFor` record the continuation makes, where it makes one), nothing
/// is out (or only what the test still holds), and five rounds in a row
/// brought no new request and no change in [activity]. Never fewer rounds
/// than [settleReal]; it fails, naming what never came.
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
    _held = null;
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'coach'},
    ];
  });
  tearDown(resetFailureSink);

  int listReads(String which) => lists[which] ?? 0;

  /// M26 · W5 · REVIEW_W1 F7: the record `stoppedFor` (still_reading.dart)
  /// makes when the write's continuation finds A no longer signed in.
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

  /// The app's scope over a coach's base page. Each generation builds it
  /// again and reads what it draws.
  Future<void> mount(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2600);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(AccountScope(overrides: overrides, child: const _App()));
    await settleReal(t);
  }

  Future<void> aba(WidgetTester t) async {
    await switchTo(t, memberB);
    await switchTo(t, memberA);
  }

  Iterable<Sent> gets(String table, String who) => server.log
      .where((s) => s.method == 'GET' && s.table == table && s.who == who);

  group('Assign Action Item (_save)', () {
    Future<void> assignHeld(WidgetTester t) async {
      await mount(t);
      expect(find.text('BASE items=0 assigned=0'), findsOneWidget,
          reason: 'premise');
      await t.tap(find.text('open assign'));
      await settleReal(t);
      await t.tap(find.text('📸 Upload Progress Photos'));
      await t.pump();
      final hold = server.hold((s) => s.table == 'action_items' && s.isWrite);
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
      _held = hold;
    }

    void stored() => server.tables['action_items'] = [
          {
            'id': 'ai-1',
            'client_id': _client,
            'coach_id': memberA,
            'title': 'Upload Progress Photos',
            'status': 'pending',
          },
        ];

    testWidgets(
        "THE defect: A -> B -> A while the assignment is out, then it lands: "
        "A's NEW page reads the client's action items again", (t) async {
      await assignHeld(t);
      await aba(t);
      expect(find.text('BASE items=0 assigned=0'), findsOneWidget,
          reason: "premise: A's new generation read them before it landed");
      final readsOfA = gets('action_items', memberA).length;
      stored();
      _held!.complete();
      await settleReal(t);
      expect(gets('action_items', memberA).length, readsOfA + 2,
          reason: 'M26-TRI-04: the refresh ran only `if (mounted)`, on the '
              'sheet gone at the switch: nothing was read again');
      expect(find.text('BASE items=1 assigned=1'), findsOneWidget);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: A -> B while it is out, then it lands: nothing is read '
        'again, for B or as A', (t) async {
      await assignHeld(t);
      await switchTo(t, memberB);
      final readsOfB = gets('action_items', memberB).length;
      final readsOfA = gets('action_items', memberA).length;
      stored();
      _held!.complete();
      // M26 · W5 · REVIEW_W1 F7: until the assignment is answered and its
      // continuation has found A gone (its stoppedFor record).
      await _settleAfter(
          t, server, (s) => s.table == 'action_items' && s.isWrite,
          also: stopped('AssignActionItemSheet._save'));
      expect(gets('action_items', memberB).length, readsOfB);
      expect(gets('action_items', memberA).length, readsOfA);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: no switch: read again and the sheet closes, as '
        'before', (t) async {
      await assignHeld(t);
      stored();
      _held!.complete();
      await settleReal(t);
      expect(find.text('BASE items=1 assigned=1'), findsOneWidget);
      expect(find.text('Quick add'), findsNothing, reason: 'the sheet closed');
      await unmountAll(t);
    });
  });

  group('Private Notes', () {
    const note = {
      'id': 'n-1',
      'client_id': _client,
      'coach_id': memberA,
      'body': 'Knee is better',
      'tag': 'general',
      'created_at': '2026-12-10T10:00:00Z',
    };
    final none = find.text('No notes yet. Add your first below.');

    Future<void> openNotes(WidgetTester t) async {
      await t.tap(find.text('open notes'));
      await settleReal(t);
    }

    Future<void> addHeld(WidgetTester t) async {
      await mount(t);
      await openNotes(t);
      expect(none, findsOneWidget, reason: 'premise');
      await t.enterText(find.byType(TextField), 'Knee is better');
      final hold = server.hold((s) => s.table == 'coach_notes' && s.isWrite);
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      await t.tap(find.byIcon(Icons.send));
      await pumpUntil(t, () => server.writes.isNotEmpty,
          what: 'the note is out');
      expect(server.writes.single.who, memberA, reason: 'premise: as A');
      _held = hold;
    }

    Future<void> deleteHeld(WidgetTester t) async {
      server.tables['coach_notes'] = [note];
      await mount(t);
      await openNotes(t);
      expect(find.text('Knee is better'), findsOneWidget, reason: 'premise');
      final hold = server.hold((s) => s.table == 'coach_notes' && s.isWrite);
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      await t.tap(find.byIcon(Icons.close));
      await pumpUntil(t, () => server.writes.isNotEmpty,
          what: 'the delete is out');
      expect(server.writes.single.method, 'DELETE', reason: 'premise');
      _held = hold;
    }

    testWidgets(
        'THE defect (add, not in TRIAGE_M26): A -> B -> A while the note is '
        'out, A reopens the notes, then it lands: they show it', (t) async {
      await addHeld(t);
      await aba(t);
      await openNotes(t);
      expect(none, findsOneWidget,
          reason: 'premise: read again before the note landed');
      server.tables['coach_notes'] = [note];
      _held!.complete();
      await settleReal(t);
      expect(find.text('Knee is better'), findsOneWidget,
          reason: 'M26-TRI-04: the refresh ran only `if (mounted)`, on the '
              'sheet closed at the switch');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'THE defect (delete): A -> B -> A while the delete is out, A reopens '
        'the notes, then it lands: the note is gone from them', (t) async {
      await deleteHeld(t);
      await aba(t);
      await openNotes(t);
      expect(find.text('Knee is better'), findsOneWidget,
          reason: 'premise: read again before the delete landed');
      server.tables['coach_notes'] = [];
      _held!.complete();
      await settleReal(t);
      expect(find.text('Knee is better'), findsNothing,
          reason: 'M26-TRI-04: coach_notes_sheet.dart:168, skipped');
      expect(none, findsOneWidget);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control (add): A -> B while it is out, then it lands: nothing is '
        'read again', (t) async {
      await addHeld(t);
      await switchTo(t, memberB);
      final reads = [
        gets('coach_notes', memberA).length,
        gets('coach_notes', memberB).length
      ];
      server.tables['coach_notes'] = [note];
      _held!.complete();
      // M26 · W5 · REVIEW_W1 F7: until the note is answered (`_add` makes no
      // stoppedFor record here: it returns at `!mounted` first).
      await _settleAfter(
          t, server, (s) => s.table == 'coach_notes' && s.isWrite);
      expect([
        gets('coach_notes', memberA).length,
        gets('coach_notes', memberB).length
      ], reads);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control (delete): A -> B while it is out, then it lands: nothing is '
        'read again', (t) async {
      await deleteHeld(t);
      await switchTo(t, memberB);
      final reads = [
        gets('coach_notes', memberA).length,
        gets('coach_notes', memberB).length
      ];
      server.tables['coach_notes'] = [];
      _held!.complete();
      // M26 · W5 · REVIEW_W1 F7: until the delete is answered and its
      // continuation has found A gone (its stoppedFor record).
      await _settleAfter(
          t, server, (s) => s.table == 'coach_notes' && s.isWrite,
          also: stopped('CoachNotesSheet.delete'));
      expect([
        gets('coach_notes', memberA).length,
        gets('coach_notes', memberB).length
      ], reads);
      await unmountAll(t);
    });

    testWidgets('control: no switch: added, then shown, as before', (t) async {
      await addHeld(t);
      server.tables['coach_notes'] = [note];
      _held!.complete();
      await settleReal(t);
      expect(find.text('Knee is better'), findsOneWidget);
      expect(t.widget<TextField>(find.byType(TextField)).controller!.text, '',
          reason: 'the composer is cleared, as before');
      await unmountAll(t);
    });

    testWidgets('control: no switch: deleted, then gone, as before', (t) async {
      await deleteHeld(t);
      server.tables['coach_notes'] = [];
      _held!.complete();
      await settleReal(t);
      expect(find.text('Knee is better'), findsNothing);
      expect(none, findsOneWidget);
      await unmountAll(t);
    });
  });

  group('Create Exercise', () {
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

    /// Save, with its last step (the relations sync) held.
    Future<void> saveHeld(WidgetTester t) async {
      await openAndType(t);
      final hold = server.hold((s) => s.table == 'sync_exercise_relations');
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      saveTap(t)();
      await pumpUntil(t, () => server.to('sync_exercise_relations').isNotEmpty,
          what: 'the save is at its last step');
      expect(server.writesBy(memberB), isEmpty, reason: 'premise');
      _held = hold;
    }

    /// Saved; then "Submit to Global Library", held.
    Future<void> submitHeld(WidgetTester t) async {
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
      _held = hold;
    }

    for (final (site, held, write) in [
      (
        'Save (create_exercise_screen.dart:1067)',
        saveHeld,
        (Sent s) => s.table == 'sync_exercise_relations'
      ),
      (
        'Submit to Global Library (create_exercise_screen.dart:1228)',
        submitHeld,
        (Sent s) => s.table == 'custom_exercises' && s.method == 'PATCH'
      ),
    ]) {
      testWidgets(
          'THE defect: $site, A -> B -> A while it is out, then it lands: '
          "A's NEW library lists are read again", (t) async {
        await held(t);
        await aba(t);
        expect(find.text('open create'), findsOneWidget,
            reason: "premise: A's new generation, at its base page");
        final mine = listReads('mine'), global = listReads('global');
        _held!.complete();
        await settleReal(t);
        expect([listReads('mine'), listReads('global')], [mine + 1, global + 1],
            reason: 'M26-TRI-04: the refresh ran only `if (mounted)`, on the '
                'screen gone at the switch');
        expect(t.takeException(), isNull);
        await unmountAll(t);
      });

      testWidgets(
          'control: $site, A -> B while it is out, then it lands: nothing is '
          'read again for B', (t) async {
        await held(t);
        await switchTo(t, memberB);
        final mine = listReads('mine'), global = listReads('global');
        _held!.complete();
        // M26 · W5 · REVIEW_W1 F7: until the write is answered and the two
        // lists are still (neither site makes a stoppedFor record here).
        await _settleAfter(t, server, write,
            activity: () => listReads('mine') + listReads('global'));
        expect([listReads('mine'), listReads('global')], [mine, global]);
        expect(t.takeException(), isNull);
        await unmountAll(t);
      });

      testWidgets('control: $site, no switch: read again, as before',
          (t) async {
        await held(t);
        final mine = listReads('mine'), global = listReads('global');
        _held!.complete();
        await settleReal(t);
        expect(
            [listReads('mine'), listReads('global')], [mine + 1, global + 1]);
        await unmountAll(t);
      });
    }
  });
}

/// The write the current test holds.
Completer<void>? _held;

/// The coach's base page, with Create Exercise pushed as the app pushes it
/// (go_router: its success dialog leaves with `context.pop()`). A router of
/// its own per account generation: AccountScope builds this again for each.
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
