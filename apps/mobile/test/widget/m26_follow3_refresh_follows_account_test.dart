import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/community/data/models/post_model.dart';
import 'package:circle_fitness/features/community/domain/community_provider.dart';
import 'package:circle_fitness/features/habits/domain/habit_provider.dart';
import 'package:circle_fitness/features/habits/presentation/habit_screen.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:circle_fitness/features/payments/presentation/upgrade_screen.dart';
import 'package:circle_fitness/features/profile/presentation/profile_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · FOLLOW3 · REVIEW_FOLLOW1 F1–F3 (and the same class found by the
// sweep): a refresh after a write went through the screen's own `ref`, a
// `mounted` gate, a gone widget's callback, or the notifier's own state.
// AccountScope gives every account generation its own container and unmounts
// the old one at a switch. After A -> B -> A while the write was out, A is
// signed in again, what started the write is gone, and A's NEW generation had
// read before the write landed: it kept the old data.
//
// Each site now reads again through `refreshForAccount`: the container A's
// generation holds NOW, and nothing when A is not signed in. A notifier that
// was replaced asks for that too.
//
// Each case: A -> B -> A, then the answer (the write's own feed is read again);
// A -> B control (nothing read); no-switch control (as before). Each control
// first waits for the write's answer to have been handed to the app and for
// what the app does with it (the record, the message, or its end).
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; the write is
// held); the plan, subscription, coach and challenge reads are counting
// overrides on every generation's container.
// HOW TO SEE IT FAIL: the lib files from
// cplus-run/mission26/impl/FOLLOW3/before/ (logs/I2_before.log).

/// [CoachToolsServer] that also knows which requests have been handed back.
class _Tracked extends CoachToolsServer {
  final answered = <Sent>[];

  @override
  void reset() {
    super.reset();
    answered.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.startsWith('/auth/v1/')) return super.send(request);
    final at = log.length;
    final answer = super.send(request);
    final sent = log[at];
    try {
      return await answer;
    } finally {
      answered.add(sent);
    }
  }
}

/// What the running test's base page draws, and the page its button opens.
/// AccountScope builds the app again for each generation from these.
List<ProviderListenable<Object?>> _watched = const [];
WidgetBuilder? _page;

class _App extends StatelessWidget {
  const _App();

  @override
  Widget build(BuildContext context) => MaterialApp(
        home: Scaffold(
          body: Consumer(builder: (context, ref, _) {
            for (final p in _watched) {
              ref.watch(p);
            }
            return TextButton(
              onPressed: () => Navigator.of(context)
                  .push(MaterialPageRoute<void>(builder: _page!)),
              child: const Text('go'),
            );
          }),
        ),
      );
}

const _coach = {'id': 'coach-a', 'first_name': 'Avery', 'last_name': 'Stone'};

Challenge _challenge() => Challenge(
      id: 'ch-1',
      title: 'Steps week',
      description: 'Walk',
      type: ChallengeType.values.first,
      status: ChallengeStatus.active,
      startDate: DateTime.now().subtract(const Duration(days: 1)),
      endDate: DateTime.now().add(const Duration(days: 6)),
      targetValue: 10,
      unit: 'days',
      myProgress: 0,
      participantCount: 3,
      leaderboard: const [],
      rewards: const [],
      badges: const [],
      isJoined: false,
      coachName: '',
      emoji: '🏃',
    );

void main() {
  final server = _Tracked();
  final reported = <AppFailure>[];
  final counts = <String, int>{};

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    counts.clear();
    _watched = const [];
    _page = null;
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB])
        {'id': u, 'role': 'client', 'coaching_mode': 'coach_guided'},
    ];
    server.tables['client_habits'] = [
      {
        'id': 'h1',
        'client_id': memberA,
        'name': 'Walk',
        'target_value': 3,
        'unit': 'times',
        'is_active': true,
      }
    ];
  });
  tearDown(resetFailureSink);

  int n(String what) => counts[what] ?? 0;
  T count<T>(String what, T value) {
    counts[what] = n(what) + 1;
    return value;
  }

  final overrides = <Override>[
    clientPlanProvider
        .overrideWith((ref) async => count('plan', ClientPlan.selfGuided)),
    membershipTierProvider
        .overrideWith((ref) async => count('tier', 'self_guided')),
    mySubscriptionsProvider.overrideWith((ref) async => count('subs', const [
          {'id': 'sub-m', 'kind': 'self_guided', 'status': 'active'},
        ])),
    assignedCoachProvider.overrideWith((ref) async => count('coach', _coach)),
    clientRelationshipProvider
        .overrideWith((ref) async => count('relationship', null)),
    myCoachesProvider.overrideWith((ref) async => count('coaches', const [])),
    liveChallengesProvider
        .overrideWith((ref) async => count('challenges', [_challenge()])),
  ];

  Future<void> mount(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(AccountScope(overrides: overrides, child: const _App()));
    await settleReal(t, rounds: 10);
  }

  Future<void> openPage(WidgetTester t) async {
    await t.tap(find.text('go'));
    await settleReal(t, rounds: 10);
  }

  Completer<void> hold(bool Function(Sent) match) {
    final c = server.hold(match);
    addTearDown(() {
      if (!c.isCompleted) c.complete();
    });
    return c;
  }

  Future<void> out(WidgetTester t, bool Function(Sent) match) async {
    await pumpUntil(t, () => server.log.any(match), what: 'the write is out');
    expect(server.log.where(match).first.who, memberA, reason: 'premise: as A');
  }

  /// The held write is answered; then what [also] names, and time for what
  /// follows it.
  Future<void> answer(
      WidgetTester t, Completer<void> held, bool Function(Sent) match,
      {bool Function()? also}) async {
    held.complete();
    await pumpUntil(
        t, () => server.answered.any(match) && (also?.call() ?? true),
        what: 'the answer, and what the app does with it',
        step: const Duration(milliseconds: 20));
    await settleReal(t, rounds: 12);
  }

  bool recorded(String origin) => reported.any((f) => f.origin == origin);

  Future<void> aba(WidgetTester t) async {
    await switchTo(t, memberB);
    await switchTo(t, memberA);
  }

  Future<void> done(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await unmountAll(t);
  }

  // ── F1 · Upgrade ───────────────────────────────────────────────────────────
  group('Upgrade (F1)', () {
    const reads = ['plan', 'tier', 'subs'];
    List<int> now() => [for (final r in reads) n(r)];
    List<int> plusOne(List<int> v) => [for (final x in v) x + 1];

    bool change(Sent s) => s.table == 'update-subscription';
    bool cancel(Sent s) => s.table == 'cancel-subscription';

    Future<void> openPlans(WidgetTester t) async {
      _watched = [
        clientPlanProvider,
        membershipTierProvider,
        mySubscriptionsProvider,
      ];
      _page = (_) => const UpgradeScreen();
      await mount(t);
      await openPage(t);
    }

    final writes = <(
      String,
      bool Function(Sent),
      String,
      String,
      Future<Completer<void>> Function(WidgetTester)
    )>[
      (
        'a plan change',
        change,
        'UpgradeScreen.planChange',
        'Your plan is now AI-Guided.',
        (t) async {
          server.answers['update-subscription'] = {'ok': true};
          await openPlans(t);
          final held = hold(change);
          await t.tap(find.text('Upgrade to AI-Guided'));
          await out(t, change);
          return held;
        }
      ),
      (
        'a plan change whose answer is lost',
        change,
        'UpgradeScreen.planChange',
        "Couldn't confirm your plan change — check your plan before trying "
            'again.',
        (t) async {
          await openPlans(t);
          server.failing = change;
          final held = hold(change);
          await t.tap(find.text('Upgrade to AI-Guided'));
          await out(t, change);
          return held;
        }
      ),
      (
        'the switch to Free',
        cancel,
        'UpgradeScreen.switchToFree',
        'Switched to the Free plan.',
        (t) async {
          server.answers['cancel-subscription'] = {'ok': true};
          await openPlans(t);
          final held = hold(cancel);
          await t.tap(find.text('Switch to Free'));
          await settleReal(t);
          await t.tap(find.text('Switch to Free').last);
          await out(t, cancel);
          return held;
        }
      ),
    ];

    for (final (what, match, origin, said, toHeld) in writes) {
      testWidgets(
          'THE defect: A -> B -> A while $what is out: A\'s plan, tier and '
          'subscriptions are read again', (t) async {
        final held = await toHeld(t);
        await aba(t);
        final before = now();
        await answer(t, held, match);
        expect(now(), plusOne(before), reason: 'F1: nothing was read again');
        await done(t);
      });

      testWidgets('control: A -> B while $what is out: nothing is read',
          (t) async {
        final held = await toHeld(t);
        await switchTo(t, memberB);
        final before = now();
        await answer(t, held, match, also: () => recorded(origin));
        expect(now(), before);
        await done(t);
      });

      testWidgets('control: no switch, $what: said, and read again', (t) async {
        final held = await toHeld(t);
        final before = now();
        await answer(t, held, match,
            also: () => find.text(said).evaluate().isNotEmpty);
        expect(now(), plusOne(before));
        await done(t);
      });
    }
  });

  // ── F2 · Profile, Cancel Coach ─────────────────────────────────────────────
  group('Cancel Coach (F2)', () {
    const coachReads = ['coach', 'relationship'];
    const planReads = ['plan', 'coaches'];
    List<int> now() => [
          for (final r in [...coachReads, ...planReads]) n(r)
        ];
    bool end(Sent s) =>
        s.table == 'coach_client_relationships' && s.method == 'PATCH';

    Future<Completer<void>> cancelHeld(WidgetTester t,
        {bool lost = false}) async {
      _watched = [
        assignedCoachProvider,
        clientRelationshipProvider,
        clientPlanProvider,
        myCoachesProvider,
      ];
      _page = (_) => const ProfileScreen();
      await mount(t);
      await openPage(t);
      await pumpUntil(t, () => find.text('Cancel Coach').evaluate().isNotEmpty,
          what: 'the coach card', step: const Duration(milliseconds: 50));
      if (lost) server.failing = end;
      final held = hold(end);
      await t.ensureVisible(find.text('Cancel Coach'));
      await t.pump();
      await t.tap(find.text('Cancel Coach'));
      await settleReal(t, rounds: 10);
      await t.tap(find.text('Cancel Coach').last);
      await out(t, end);
      await settleReal(t);
      return held;
    }

    const failed = 'Could not end coaching. Nothing was changed. Try again.';

    for (final lost in [false, true]) {
      final what = lost ? 'an end whose answer is lost' : 'the end';
      testWidgets(
          'THE defect: A -> B -> A while $what is out: the coach, the '
          "relationship, the plan and the coach list are read again in A's "
          'new generation', (t) async {
        final held = await cancelHeld(t, lost: lost);
        await aba(t);
        final before = now();
        await answer(t, held, end);
        expect(now(), [for (final x in before) x + 1],
            reason: 'F2: the ended coach stayed');
        expect(find.byType(SnackBar), findsNothing);
        await done(t);
      });

      testWidgets('control: A -> B while $what is out: nothing is read',
          (t) async {
        final held = await cancelHeld(t, lost: lost);
        await switchTo(t, memberB);
        final before = now();
        await answer(t, held, end,
            also: () => recorded('MyCoachSection.cancelCoach'));
        expect(now(), before);
        expect(find.byType(SnackBar), findsNothing);
        await done(t);
      });
    }

    testWidgets('control: no switch: said, and each read once, as before',
        (t) async {
      final held = await cancelHeld(t);
      final before = now();
      await answer(t, held, end,
          also: () => find.byType(SnackBar).evaluate().isNotEmpty);
      expect(now(), [for (final x in before) x + 1]);
      await done(t);
    });

    testWidgets(
        'control: no switch, a failed end: the coach is read again, the plan '
        'is not, as before', (t) async {
      final held = await cancelHeld(t, lost: true);
      final before = now();
      await answer(t, held, end,
          also: () => find.text(failed).evaluate().isNotEmpty);
      expect(now(), [before[0] + 1, before[1] + 1, before[2], before[3]]);
      await done(t);
    });
  });

  // ── F3 · Add habit ─────────────────────────────────────────────────────────
  group('Add habit (F3)', () {
    bool insert(Sent s) => s.table == 'client_habits' && s.method == 'POST';
    int habitReads() => server.log
        .where((s) =>
            s.table == 'client_habits' && s.method == 'GET' && s.who == memberA)
        .length;

    Future<Completer<void>> addHeld(WidgetTester t, {bool lost = false}) async {
      _watched = [liveHabitNotifierProvider];
      _page = (_) => const HabitScreen();
      await mount(t);
      await openPage(t);
      await t.tap(find.text('Add').first);
      await settleReal(t, rounds: 10);
      await t.enterText(
          find.widgetWithText(TextField, 'e.g. Morning Walk'), 'Stretch');
      await t.pump();
      if (lost) server.failing = insert;
      final held = hold(insert);
      final save = find.byType(FilledButton).evaluate().isNotEmpty
          ? find.byType(FilledButton).last
          : find.byType(ElevatedButton).last;
      await t.ensureVisible(save);
      await t.pump();
      await t.tap(save);
      await out(t, insert);
      return held;
    }

    for (final lost in [false, true]) {
      final what = lost ? 'a save whose answer is lost' : 'the save';
      testWidgets(
          'THE defect: A -> B -> A while $what is out: the habits A reopened '
          'are read again', (t) async {
        final held = await addHeld(t, lost: lost);
        await aba(t);
        final before = habitReads();
        await answer(t, held, insert);
        expect(habitReads(), before + 1, reason: 'F3: nothing was read again');
        expect(recorded('AddHabitSheet.save'), lost,
            reason: 'a saved habit was recorded as a failed save');
        await done(t);
      });

      testWidgets('control: A -> B while $what is out: nothing is read',
          (t) async {
        final held = await addHeld(t, lost: lost);
        await switchTo(t, memberB);
        await settleReal(t, rounds: 10);
        final before = habitReads();
        final asB = server.log.where((s) => s.who == memberB).length;
        await answer(t, held, insert,
            also: () => recorded(
                lost ? 'AddHabitSheet.save' : 'AddHabitSheet.identity'));
        expect(habitReads(), before);
        expect(server.log.where((s) => s.who == memberB).length, asB,
            reason: 'nothing is read for B either');
        await done(t);
      });
    }

    testWidgets(
        'control: no switch: the sheet closes and the list is read once',
        (t) async {
      final held = await addHeld(t);
      final before = habitReads();
      await answer(t, held, insert,
          also: () => find.text('e.g. Morning Walk').evaluate().isEmpty);
      expect(habitReads(), before + 1);
      await done(t);
    });
  });

  // ── F3 and the sweep · notifiers that only updated themselves ──────────────
  group('a replaced notifier (F3, sweep)', () {
    bool Function(Sent) to(String table, [String? method]) =>
        (s) => s.table == table && (method == null || s.method == method);
    int Function() gets(String table, {String? having}) => () => server.log
        .where((s) =>
            s.table == table &&
            s.method == 'GET' &&
            s.who == memberA &&
            (having == null || s.query.contains(having)))
        .length;

    ProviderContainer live(WidgetTester t) => ProviderScope.containerOf(
        t.element(find.text('go', skipOffstage: false)));

    // (what, the base page's reads, the write held, the call as the widgets
    // make it, how the feed's reads are counted, what a no-switch run reads)
    final writes = <(
      String,
      ProviderListenable<Object?> Function(),
      bool Function(Sent),
      Future<Object?> Function(ProviderContainer),
      int Function(),
      int,
    )>[
      (
        'a habit tick',
        () => liveHabitNotifierProvider,
        to('habit_logs', 'POST'),
        (c) => c.read(liveHabitNotifierProvider.notifier).toggleComplete('h1'),
        gets('client_habits'),
        0,
      ),
      (
        'a habit value',
        () => liveHabitNotifierProvider,
        to('habit_logs', 'POST'),
        (c) => c.read(liveHabitNotifierProvider.notifier).updateValue('h1', 2),
        gets('client_habits'),
        0,
      ),
      (
        'a reaction',
        () => postNotifierProvider,
        to('post_reactions', 'POST'),
        (c) => c
            .read(postNotifierProvider.notifier)
            .toggleReaction('p1', ReactionType.fire),
        gets('community_posts', having: 'order='),
        0,
      ),
      (
        'a comment',
        () => postNotifierProvider,
        to('post_comments', 'POST'),
        (c) => c.read(postNotifierProvider.notifier).addComment('p1', 'Well'),
        gets('community_posts', having: 'order='),
        1,
      ),
      (
        'a new post',
        () => postNotifierProvider,
        to('community_posts', 'POST'),
        (c) => c.read(postNotifierProvider.notifier).addPost('Hello'),
        gets('community_posts', having: 'order='),
        0,
      ),
      (
        "a post's delete",
        () => postNotifierProvider,
        to('delete_own_community_content'),
        (c) => c.read(postNotifierProvider.notifier).deletePost('p1'),
        gets('community_posts', having: 'order='),
        0,
      ),
      (
        "a comment's delete",
        () => postNotifierProvider,
        to('delete_own_community_content'),
        (c) => c.read(postNotifierProvider.notifier).deleteComment('p1', 'c1'),
        gets('community_posts', having: 'order='),
        0,
      ),
      (
        'a block',
        () => postNotifierProvider,
        to('community_blocks', 'POST'),
        (c) => c.read(postNotifierProvider.notifier).blockAuthor('m-9'),
        gets('community_posts', having: 'order='),
        0,
      ),
      (
        'an unblock',
        () => postNotifierProvider,
        to('community_blocks', 'DELETE'),
        (c) => c.read(postNotifierProvider.notifier).unblock('m-9'),
        gets('community_posts', having: 'order='),
        1,
      ),
      (
        'a group join',
        () => groupNotifierProvider,
        to('community_group_members', 'POST'),
        (c) => c.read(groupNotifierProvider.notifier).joinGroup('g1'),
        gets('community_groups'),
        0,
      ),
      (
        'a group leave',
        () => groupNotifierProvider,
        to('community_group_members', 'DELETE'),
        (c) => c.read(groupNotifierProvider.notifier).leaveGroup('g1'),
        gets('community_groups'),
        0,
      ),
      (
        'a challenge join',
        () => challengeNotifierProvider,
        to('challenge_participants', 'POST'),
        (c) => c.read(challengeNotifierProvider.notifier).joinChallenge('ch-1'),
        () => n('challenges'),
        0,
      ),
    ];

    for (final (what, feed, match, call, feedReads, noSwitch) in writes) {
      /// The write is out, as A; what [call] returns ends when it has been
      /// dealt with.
      Future<(Completer<void>, List<bool>)> sent(WidgetTester t) async {
        _watched = [feed()];
        _page = (_) => const Scaffold();
        await mount(t);
        final held = hold(match);
        final ended = <bool>[];
        final future = call(live(t));
        unawaited(future.then<void>((_) => ended.add(true),
            onError: (Object _) => ended.add(false)));
        await out(t, match);
        return (held, ended);
      }

      for (final lost in [false, true]) {
        final answered = lost ? 'its answer is lost' : 'it lands';
        testWidgets(
            'THE defect: A -> B -> A while $what is out, then $answered: '
            "A's new list is read again", (t) async {
          if (lost) server.failing = match;
          final (held, ended) = await sent(t);
          await aba(t);
          final before = feedReads();
          await answer(t, held, match, also: () => ended.isNotEmpty);
          expect(feedReads(), before + 1,
              reason: 'the replaced notifier read nothing for its successor');
          await done(t);
        });
      }

      testWidgets('control: A -> B while $what is out: nothing is read as A',
          (t) async {
        final (held, ended) = await sent(t);
        await switchTo(t, memberB);
        await settleReal(t, rounds: 10);
        final before = feedReads();
        final asB = server.log.where((s) => s.who == memberB).length;
        await answer(t, held, match, also: () => ended.isNotEmpty);
        expect(feedReads(), before);
        expect(server.log.where((s) => s.who == memberB).length, asB,
            reason: 'nothing is read for B either');
        await done(t);
      });

      testWidgets('control: no switch, $what: $noSwitch read(s), as before',
          (t) async {
        final (held, ended) = await sent(t);
        final before = feedReads();
        await answer(t, held, match, also: () => ended.isNotEmpty);
        expect(ended, [true], reason: 'premise: it was taken');
        expect(feedReads(), before + noSwitch);
        await done(t);
      });
    }
  });
}
