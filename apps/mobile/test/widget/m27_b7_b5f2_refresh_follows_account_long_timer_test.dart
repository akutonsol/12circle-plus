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

// Mission 27 · B7 · item J (REVIEW_B5 B5-F2; the D-25 test limit). The
// controls of m26_w2_sec04_refresh_follows_account_test.dart (:313 Switch to
// Free A -> B, :328 Switch to Free sign-out, :412 Stop A -> B, :518 Apply
// A -> B) assert "nothing is read again" after `_settleAfter`: 80 ms of fake
// time a round, at least 5 still rounds, so about 0.4 s. A wrong-account
// refresh held on a timer of about 0.4 s to 6.4 s fires after the
// assertions (unmountAll then pumps 6 s), and the control passes.
//
// Here each control is replayed with the same steps and the same assertions,
// then the fake clock is moved past every timer up to ten minutes (the real
// event loop turning between steps; `_passEveryTimer`, as
// m27_b5_d25_cycle_lands_long_timer_test.dart), and the same exact counts are
// asserted again. The M26 file is not changed.
//
// MOCKED: as the M26 file (support/coach_tools_server.dart; real auth for A
// and B; the reads overridden with counting reads on every generation's
// container; the coaching mode is the real notifier).
// HOW TO SEE IT FAIL: the `j_*_wrong_refresh_after_2s` mutants (B7
// logs/mut_j_*.log): the site also refreshes, 2 s later, the account signed
// in then (B, or nobody). The M26 file passes them (blind); this file fails.

final _reads = <String, Map<String, int>>{};

int _readsOf(String name, String who) => _reads[name]?[who] ?? 0;

var _coaches = <Map<String, dynamic>>[];

int _allReads() =>
    _reads.values.fold(0, (n, of) => of.values.fold(n, (m, v) => m + v));

/// As the M26 file's [CoachToolsServer] that knows which requests are out.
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
/// nothing is out (or only what the test holds), and five rounds in a row
/// brought no new request and no new counted read.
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

/// B5-F2: the fake clock moved past every timer up to ten minutes (1 s steps,
/// then 10 s, then 1 min), the real event loop turning between steps, then
/// settled again (as m27_b5_d25_cycle_lands_long_timer_test.dart).
Future<void> _passEveryTimer(
    WidgetTester t, _Tracked server, bool Function(Sent) match) async {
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
  await _settleAfter(t, server, match);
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

  int modeReads(String who) => server.log
      .where((s) =>
          s.method == 'GET' &&
          s.table == 'user_profiles' &&
          s.who == who &&
          s.query.contains('select=coaching_mode'))
      .length;

  Map<String, int> snapshot(List<String> names, String who) =>
      {for (final n in names) n: _readsOf(n, who)};

  Completer<void> holdOf(bool Function(Sent) match) {
    final hold = server.hold(match);
    addTearDown(() {
      if (!hold.isCompleted) hold.complete();
    });
    return hold;
  }

  group('Manage Subscription › Switch to Free (_cancelPlan)', () {
    const three = ['plan', 'tier', 'subscriptions'];

    Future<Completer<void>> switchHeld(WidgetTester t) async {
      await mount(t);
      await t.tap(find.text('open subscription'));
      await settleReal(t);
      await t.tap(find.textContaining('Cancel').first);
      await settleReal(t);
      expect(find.text('Switch to Free?'), findsOneWidget,
          reason: 'premise: the dialog');
      final hold = holdOf(_cancel);
      await t.tap(find.text('Switch to Free'));
      await pumpUntil(t, () => server.to('cancel-subscription').isNotEmpty,
          what: 'the cancellation is out');
      expect(server.to('cancel-subscription').single.who, memberA,
          reason: 'premise: as A');
      return hold;
    }

    testWidgets(
        'control (sec04 :313): A -> B while it is out, then it lands: '
        'nothing is read again, for B or as A, also once every timer up to '
        'ten minutes has run', (t) async {
      final hold = await switchHeld(t);
      await switchTo(t, memberB);
      final ofA = snapshot(three, memberA);
      final ofB = snapshot(three, memberB);
      hold.complete();
      await _settleAfter(t, server, _cancel);
      expect(snapshot(three, memberA), ofA, reason: 'as the M26 control');
      expect(snapshot(three, memberB), ofB, reason: 'as the M26 control');

      await _passEveryTimer(t, server, _cancel);
      expect(snapshot(three, memberA), ofA,
          reason: 'B5-F2: nothing is read again, however late');
      expect(snapshot(three, memberB), ofB,
          reason: 'B5-F2: nothing is read again for B, however late');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control (sec04 :328): A signs out while it is out, then it lands: '
        'nothing is read again, also once every timer up to ten minutes has '
        'run', (t) async {
      final hold = await switchHeld(t);
      await signOutNow(t);
      final ofA = snapshot(three, memberA);
      final ofNobody = snapshot(three, 'nobody');
      hold.complete();
      await _settleAfter(t, server, _cancel);
      expect(snapshot(three, memberA), ofA, reason: 'as the M26 control');
      expect(snapshot(three, 'nobody'), ofNobody, reason: 'as the M26 control');

      await _passEveryTimer(t, server, _cancel);
      expect(snapshot(three, memberA), ofA,
          reason: 'B5-F2: nothing is read again, however late');
      expect(snapshot(three, 'nobody'), ofNobody,
          reason: 'B5-F2: nothing is read again signed out, however late');
      expect(t.takeException(), isNull);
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

    testWidgets(
        'control (sec04 :412): A -> B while it is out, then it lands: '
        'nothing is read again, for B or as A, also once every timer up to '
        'ten minutes has run', (t) async {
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
      final hold = holdOf(_endCoaching);
      await t.tap(find.text('Yes, stop'));
      await pumpUntil(t, () => server.writes.isNotEmpty,
          what: 'the end of coaching is out');
      expect(server.writes.single.who, memberA, reason: 'premise: as A');
      await switchTo(t, memberB);
      final ofA = snapshot(five, memberA);
      final ofB = snapshot(five, memberB);
      hold.complete();
      await _settleAfter(t, server, _endCoaching);
      expect(snapshot(five, memberA), ofA, reason: 'as the M26 control');
      expect(snapshot(five, memberB), ofB, reason: 'as the M26 control');

      await _passEveryTimer(t, server, _endCoaching);
      expect(snapshot(five, memberA), ofA,
          reason: 'B5-F2: nothing is read again, however late');
      expect(snapshot(five, memberB), ofB,
          reason: 'B5-F2: nothing is read again for B, however late');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });

  group('Settings › Coaching Mode › Apply (setMode, then the sheet)', () {
    const all = [
      'plan',
      'assigned workouts',
      'assigned coach',
      'relationship',
      'coaches'
    ];

    testWidgets(
        'control (sec04 :518): A -> B while it is out, then it lands: '
        'nothing is read again, for B or as A, also once every timer up to '
        'ten minutes has run', (t) async {
      await mount(t);
      await t.tap(find.text('open settings'));
      await settleReal(t);
      await t.tap(find.text('Self Guided').last);
      await settleReal(t);
      expect(find.text('You can switch modes at any time.'), findsOneWidget,
          reason: 'premise: the sheet');
      await t.tap(find.text('AI Guided').last);
      await t.pump();
      final hold = holdOf(_setMode);
      await t.tap(find.text('Apply'));
      await pumpUntil(t, () => server.writes.isNotEmpty,
          what: 'the mode is out');
      expect(server.writes.single.who, memberA, reason: 'premise: as A');
      expect(server.writes.single.body, contains('ai_guided'));
      await switchTo(t, memberB);
      final ofA = snapshot(all, memberA);
      final ofB = snapshot(all, memberB);
      final modeOfB = modeReads(memberB);
      server.tables['user_profiles']!
          .firstWhere((r) => r['id'] == memberA)['coaching_mode'] = 'ai_guided';
      hold.complete();
      await _settleAfter(t, server, _setMode);
      expect(snapshot(all, memberA), ofA, reason: 'as the M26 control');
      expect(snapshot(all, memberB), ofB, reason: 'as the M26 control');
      expect(modeReads(memberB), modeOfB, reason: 'as the M26 control');

      await _passEveryTimer(t, server, _setMode);
      expect(snapshot(all, memberA), ofA,
          reason: 'B5-F2: nothing is read again, however late');
      expect(snapshot(all, memberB), ofB,
          reason: 'B5-F2: nothing is read again for B, however late');
      expect(modeReads(memberB), modeOfB);
      expect(find.text('BASE mode=Self Guided'), findsOneWidget,
          reason: "B's mode, untouched");
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });
}

/// A member's base page (as the M26 file's).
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
