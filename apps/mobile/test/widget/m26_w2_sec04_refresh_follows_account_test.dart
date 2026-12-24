import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/coaching_mode/domain/coaching_mode_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:circle_fitness/features/payments/presentation/manage_subscription_screen.dart';
import 'package:circle_fitness/features/settings/presentation/settings_screen.dart';
import 'package:circle_fitness/features/workout/data/models/workout_model.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · W2 · M25-SEC-04 residual R3 + REVIEW_FIX5 N4 (TRIAGE_M26 §2):
// the refreshes after an awaited write that ran only `if (mounted)`.
//
// AccountScope gives every account generation its own container and unmounts
// the old tree at a switch. A member starts a write; while it is out the
// account goes A -> B -> A; then it lands. A is signed in again, every owner
// check passes, but the screen (or notifier) that started the write is gone:
// `if (!mounted) return` skipped the re-reads, and what A's NEW generation had
// read before the write landed stayed until a reload. Nothing crossed
// accounts. The sites:
//  * Manage Subscription › Switch to Free (`_cancelPlan`): the plan, the
//    membership tier and the subscriptions;
//  * Manage Subscription › Stop (`_stopCoach`): the five coaching reads;
//  * `CoachingModeNotifier.setMode` (coaching_mode_provider.dart): the plan,
//    the program, nutrition and habits (and, in another generation, the mode
//    itself, which that generation read before the write landed);
//  * the Settings coaching-mode sheet (`_applyOnce`, REVIEW_FIX5 N4): My Coach
//    (assigned coach, relationship, coaches).
// Each now refreshes through `refreshForAccount(captured, owner, …)`
// (account_scope.dart) BEFORE its mounted return: the container A's
// generation holds NOW; nothing when A is not signed in. Driven here under the
// REAL AccountScope and the real auth client, each with the A -> B control
// (nothing is read again for B, or as A) and a no-switch control (read again,
// as before); Switch to Free also with a sign-out control.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; the write
// is held); the reads are overridden with counting reads on every
// generation's container (AccountScope.overrides), as FIX5's test does. The
// coaching mode itself is the real notifier, read from the fake server.
// HOW TO SEE IT FAIL: the three lib files from
// cplus-run/mission26/impl/W2/before/ (logs/SEC04_before.log).
// M26 · W5 · REVIEW_W2 F8: the controls (and the no-switch "the mode is not
// read again") assert once the released write HAS been answered and nothing
// more comes ([_settleAfter]), not after a fixed budget. No expected value
// changed.

/// Reads per name, per member.
final _reads = <String, Map<String, int>>{};

int _readsOf(String name, String who) => _reads[name]?[who] ?? 0;

/// The coaches the member has (Stop needs one; Apply skips the end-coaching
/// prompt with none).
var _coaches = <Map<String, dynamic>>[];

/// The write the current test holds.
Completer<void>? _held;

/// Every counted read so far, of every name and member.
int _allReads() =>
    _reads.values.fold(0, (n, of) => of.values.fold(n, (m, v) => m + v));

/// M26 · W5 · REVIEW_W2 F8: [CoachToolsServer] that also knows which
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

/// M26 · W5 · REVIEW_W2 F8: what a control's "nothing is read again" is
/// asserted after, once the held write is released. Was: [settleReal] alone
/// (5 rounds of 5 ms of real time and an 80 ms frame), with no sign that the
/// write had even been answered. Now: the same rounds, as many as it takes,
/// until the write [match] names HAS been answered, nothing is out (or only
/// what the test still holds), and five rounds in a row brought no new
/// request and no new counted read. Never fewer rounds than [settleReal]; it
/// fails, naming what never came.
Future<void> _settleAfter(
    WidgetTester t, _Tracked server, bool Function(Sent) match) async {
  final clock = Stopwatch()..start();
  var still = 0;
  var seen = -1;
  while (still < 5) {
    if (clock.elapsed > const Duration(seconds: 30)) {
      fail('Not settled after 30 s: the write answered: '
          '${server.answered.any(match)}; idle: ${server.idle}.');
    }
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await t.pump(const Duration(milliseconds: 80));
    final now = server.log.length + _allReads();
    still = server.answered.any(match) && server.idle && now == seen
        ? still + 1
        : 0;
    seen = now;
  }
}

bool _cancel(Sent s) => s.table == 'cancel-subscription';
bool _endCoaching(Sent s) =>
    s.table == 'coach_client_relationships' && s.isWrite;
bool _setMode(Sent s) => s.table == 'user_profiles' && s.isWrite;

void main() {
  final server = _Tracked();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    _reads.clear();
    _coaches = [];
    _held = null;
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB])
        {'id': u, 'role': 'client', 'coaching_mode': 'self_guided'},
    ];
    server.answers['cancel-subscription'] = {'ok': true};
  });
  tearDown(resetFailureSink);

  void count(Ref ref, String name) {
    final who = ref.watch(currentUserProvider)?.id ?? 'nobody';
    final of = _reads.putIfAbsent(name, () => {});
    of[who] = (of[who] ?? 0) + 1;
  }

  Override counted<T>(String name, FutureProvider<T> p, T Function() value) =>
      p.overrideWith((ref) async {
        count(ref, name);
        return value();
      });

  final overrides = <Override>[
    tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    currentUserProfileProvider.overrideWith((ref) async {
      final user = ref.watch(currentUserProvider);
      if (user == null) return null;
      return {
        'id': user.id,
        'role': 'client',
        'first_name': 'Ana',
        'last_name': 'Lee',
        'unit_preference': 'metric',
        'notif_workout_reminders': true,
        'notif_checkin_reminders': true,
        'notif_coach_messages': true,
        'notif_progress_updates': true,
        'notif_challenges': false,
        'notif_community': false,
      };
    }),
    counted('plan', clientPlanProvider, () => ClientPlan.selfGuided),
    counted('tier', membershipTierProvider, () => 'self_guided'),
    counted(
        'subscriptions',
        mySubscriptionsProvider,
        () => [
              {
                'id': 'sub-1',
                'kind': 'self_guided',
                'status': 'active',
                'current_period_end': '2027-03-03T12:00:00Z',
              }
            ]),
    counted('coaches', myCoachesProvider, () => _coaches),
    counted('assigned coach', assignedCoachProvider,
        () => <String, dynamic>{'id': 'c-1'}),
    counted('relationship', clientRelationshipProvider,
        () => <String, dynamic>{'coach_id': 'c-1'}),
    counted('assigned workouts', assignedWorkoutsProvider, () => <Workout>[]),
  ];

  Future<void> mount(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 3000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(AccountScope(overrides: overrides, child: const _App()));
    await settleReal(t);
    expect(find.text('BASE mode=Self Guided'), findsOneWidget,
        reason: 'premise');
  }

  Future<void> aba(WidgetTester t) async {
    await switchTo(t, memberB);
    await switchTo(t, memberA);
    expect(find.text('BASE mode=Self Guided'), findsOneWidget,
        reason: "premise: A's new generation, at its base page");
  }

  /// The mode as read from the server (the notifier's own read), by member.
  int modeReads(String who) => server.log
      .where((s) =>
          s.method == 'GET' &&
          s.table == 'user_profiles' &&
          s.who == who &&
          s.query.contains('select=coaching_mode'))
      .length;

  Map<String, int> snapshot(List<String> names, String who) =>
      {for (final n in names) n: _readsOf(n, who)};

  Map<String, int> plus(Map<String, int> before, int by) =>
      {for (final e in before.entries) e.key: e.value + by};

  group('Manage Subscription › Switch to Free (_cancelPlan)', () {
    const three = ['plan', 'tier', 'subscriptions'];

    Future<void> switchHeld(WidgetTester t) async {
      await mount(t);
      await t.tap(find.text('open subscription'));
      await settleReal(t);
      await t.tap(find.textContaining('Cancel').first);
      await settleReal(t);
      expect(find.text('Switch to Free?'), findsOneWidget,
          reason: 'premise: the dialog');
      final hold = server.hold((s) => s.table == 'cancel-subscription');
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      await t.tap(find.text('Switch to Free'));
      await pumpUntil(t, () => server.to('cancel-subscription').isNotEmpty,
          what: 'the cancellation is out');
      expect(server.to('cancel-subscription').single.who, memberA,
          reason: 'premise: as A');
      _held = hold;
    }

    testWidgets(
        'THE defect: A -> B -> A while the cancellation is out, then it '
        "lands: A's NEW generation reads the plan, tier and subscriptions "
        'again', (t) async {
      await switchHeld(t);
      await aba(t);
      final before = snapshot(three, memberA);
      final ofB = snapshot(three, memberB);
      _held!.complete();
      await settleReal(t);
      expect(snapshot(three, memberA), plus(before, 1),
          reason: 'M25-SEC-04 R3: the re-reads ran only `if (mounted)`, on '
              'the screen gone at the switch');
      expect(snapshot(three, memberB), ofB, reason: 'nothing for B');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: A -> B while it is out, then it lands: nothing is read '
        'again, for B or as A', (t) async {
      await switchHeld(t);
      await switchTo(t, memberB);
      final ofA = snapshot(three, memberA);
      final ofB = snapshot(three, memberB);
      _held!.complete();
      await _settleAfter(t, server, _cancel); // M26 · W5 · REVIEW_W2 F8
      expect(snapshot(three, memberA), ofA);
      expect(snapshot(three, memberB), ofB);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: A signs out while it is out, then it lands: nothing is '
        'read again', (t) async {
      await switchHeld(t);
      await signOutNow(t);
      final ofA = snapshot(three, memberA);
      final ofNobody = snapshot(three, 'nobody');
      _held!.complete();
      await _settleAfter(t, server, _cancel); // M26 · W5 · REVIEW_W2 F8
      expect(snapshot(three, memberA), ofA);
      expect(snapshot(three, 'nobody'), ofNobody);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets('control: no switch: read again, and said, as before',
        (t) async {
      await switchHeld(t);
      final before = snapshot(three, memberA);
      _held!.complete();
      await settleReal(t);
      expect(snapshot(three, memberA), plus(before, 1));
      expect(find.text('Switched to the Free plan.'), findsOneWidget);
      await unmountAll(t);
    });
  });

  group('Manage Subscription › Stop (_stopCoach)', () {
    const five = [
      'coaches',
      'subscriptions',
      'plan',
      'assigned coach',
      'relationship'
    ];

    Future<void> stopHeld(WidgetTester t) async {
      _coaches = [
        {
          'id': 'rel-1',
          'coach_id': 'c-1',
          'status': 'active',
          'coach': {'first_name': 'Anna', 'last_name': 'Coach'},
        }
      ];
      server.tables['coach_client_relationships'] = [
        {'id': 'rel-1', 'client_id': memberA, 'coach_id': 'c-1'}
      ];
      await mount(t);
      await t.tap(find.text('open subscription'));
      await settleReal(t);
      await t.tap(find.text('Stop'));
      await settleReal(t);
      expect(find.text('Stop working with Anna Coach?'), findsOneWidget,
          reason: 'premise: the dialog');
      final hold = server
          .hold((s) => s.table == 'coach_client_relationships' && s.isWrite);
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      await t.tap(find.text('Yes, stop'));
      await pumpUntil(t, () => server.writes.isNotEmpty,
          what: 'the end of coaching is out');
      expect(server.writes.single.who, memberA, reason: 'premise: as A');
      _held = hold;
    }

    testWidgets(
        'THE defect: A -> B -> A while the end of coaching is out, then it '
        "lands: A's NEW generation reads the five coaching reads again",
        (t) async {
      await stopHeld(t);
      await aba(t);
      final before = snapshot(five, memberA);
      final ofB = snapshot(five, memberB);
      _held!.complete();
      await settleReal(t);
      expect(snapshot(five, memberA), plus(before, 1),
          reason: 'M25-SEC-04 R3: `_refreshCoaching` ran only `if (mounted)`');
      expect(snapshot(five, memberB), ofB, reason: 'nothing for B');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: A -> B while it is out, then it lands: nothing is read '
        'again, for B or as A', (t) async {
      await stopHeld(t);
      await switchTo(t, memberB);
      final ofA = snapshot(five, memberA);
      final ofB = snapshot(five, memberB);
      _held!.complete();
      await _settleAfter(t, server, _endCoaching); // M26 · W5 · REVIEW_W2 F8
      expect(snapshot(five, memberA), ofA);
      expect(snapshot(five, memberB), ofB);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets('control: no switch: read again, and said, as before',
        (t) async {
      await stopHeld(t);
      final before = snapshot(five, memberA);
      _held!.complete();
      await settleReal(t);
      expect(snapshot(five, memberA), plus(before, 1));
      expect(find.text('Coaching ended. Your coach has been notified.'),
          findsOneWidget);
      await unmountAll(t);
    });
  });

  group('Settings › Coaching Mode › Apply (setMode, then the sheet)', () {
    /// `CoachingModeNotifier.setMode`'s own list (two of it).
    const modeList = ['plan', 'assigned workouts'];

    /// The sheet's tail (REVIEW_FIX5 N4).
    const sheetList = ['assigned coach', 'relationship', 'coaches'];

    Future<void> applyHeld(WidgetTester t) async {
      await mount(t);
      await t.tap(find.text('open settings'));
      await settleReal(t);
      await t.tap(find.text('Self Guided').last);
      await settleReal(t);
      expect(find.text('You can switch modes at any time.'), findsOneWidget,
          reason: 'premise: the sheet');
      await t.tap(find.text('AI Guided').last);
      await t.pump();
      final hold = server.hold((s) => s.table == 'user_profiles' && s.isWrite);
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      await t.tap(find.text('Apply'));
      await pumpUntil(t, () => server.writes.isNotEmpty,
          what: 'the mode is out');
      expect(server.writes.single.who, memberA, reason: 'premise: as A');
      expect(server.writes.single.body, contains('ai_guided'));
      _held = hold;
    }

    void stored() => server.tables['user_profiles']!
        .firstWhere((r) => r['id'] == memberA)['coaching_mode'] = 'ai_guided';

    testWidgets(
        'THE defect (setMode): A -> B -> A while the mode is out, then it '
        "lands: A's NEW generation reads the plan, the program and the mode "
        'again', (t) async {
      await applyHeld(t);
      await aba(t);
      final before = snapshot(modeList, memberA);
      final modeBefore = modeReads(memberA);
      final ofB = snapshot(modeList, memberB);
      stored();
      _held!.complete();
      await settleReal(t);
      expect(snapshot(modeList, memberA), plus(before, 1),
          reason: 'M25-SEC-04 R3: setMode returned at `if (!mounted)` (the '
              "notifier of A's first container, disposed)");
      expect(modeReads(memberA), modeBefore + 1,
          reason: "A's new generation read the mode before the write landed");
      expect(find.text('BASE mode=AI Guided'), findsOneWidget,
          reason: "A's new generation kept the old mode until a reload");
      expect(snapshot(modeList, memberB), ofB, reason: 'nothing for B');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'THE defect (the sheet, REVIEW_FIX5 N4): A -> B -> A while the mode '
        "is out, then it lands: A's NEW generation reads My Coach again",
        (t) async {
      await applyHeld(t);
      await aba(t);
      final before = snapshot(sheetList, memberA);
      final ofB = snapshot(sheetList, memberB);
      stored();
      _held!.complete();
      await settleReal(t);
      expect(snapshot(sheetList, memberA), plus(before, 1),
          reason: 'REVIEW_FIX5 N4: `if (!mounted …) return` skipped the '
              'three re-reads');
      expect(snapshot(sheetList, memberB), ofB, reason: 'nothing for B');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: A -> B while it is out, then it lands: nothing is read '
        'again, for B or as A', (t) async {
      await applyHeld(t);
      await switchTo(t, memberB);
      const all = [...modeList, ...sheetList];
      final ofA = snapshot(all, memberA);
      final ofB = snapshot(all, memberB);
      final modeOfB = modeReads(memberB);
      stored();
      _held!.complete();
      await _settleAfter(t, server, _setMode); // M26 · W5 · REVIEW_W2 F8
      expect(snapshot(all, memberA), ofA);
      expect(snapshot(all, memberB), ofB);
      expect(modeReads(memberB), modeOfB);
      expect(find.text('BASE mode=Self Guided'), findsOneWidget,
          reason: "B's mode, untouched");
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: no switch: read again, the sheet closes, the mode is not '
        'read again (it is set), as before', (t) async {
      await applyHeld(t);
      const all = [...modeList, ...sheetList];
      final before = snapshot(all, memberA);
      final modeBefore = modeReads(memberA);
      stored();
      _held!.complete();
      await _settleAfter(t, server, _setMode); // M26 · W5 · REVIEW_W2 F8
      expect(snapshot(all, memberA), plus(before, 1));
      expect(modeReads(memberA), modeBefore,
          reason: 'the notifier holds the mode it set');
      expect(find.text('You can switch modes at any time.'), findsNothing,
          reason: 'the sheet closed');
      expect(reported, isEmpty);
      await unmountAll(t);
    });
  });
}

/// A member's base page, with the two screens pushed as the app pushes them.
/// A router of its own per account generation: AccountScope builds this
/// again for each.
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
              // What A's Home, Profile and gates hold.
              ref.watch(clientPlanProvider);
              ref.watch(membershipTierProvider);
              ref.watch(mySubscriptionsProvider);
              ref.watch(myCoachesProvider);
              ref.watch(assignedCoachProvider);
              ref.watch(clientRelationshipProvider);
              ref.watch(assignedWorkoutsProvider);
              final mode = ref.watch(coachingModeNotifierProvider);
              return Column(children: [
                Text('BASE mode=${coachingModeLabel(mode)}'),
                TextButton(
                    onPressed: () => context.push('/subscription'),
                    child: const Text('open subscription')),
                TextButton(
                    onPressed: () => context.push('/settings'),
                    child: const Text('open settings')),
              ]);
            }))),
    GoRoute(
        path: '/subscription',
        builder: (_, __) => const ManageSubscriptionScreen()),
    GoRoute(path: '/settings', builder: (_, __) => const SettingsScreen()),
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
