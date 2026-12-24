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
import 'package:circle_fitness/features/profile/presentation/profile_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · B7 · D-17 (M26-TIA-3). The cases of
// m26_follow3_refresh_follows_account_test.dart named "answer is lost"
// (Cancel Coach :358, Add habit :441, the replaced notifiers :639) make the
// fake answer `failing`: 500 with code XX000, which `definitelyRefused`
// takes for a definite refusal. No reply was dropped there.
//
// Here the same cases with a TRULY lost reply: the server takes the request
// (held, then answered: it is made), and the answer never reaches the app
// (the client gets `http.ClientException`, as a connection that drops after
// sending). The expected outcomes are the M26 file's own: the reads follow
// the account whatever the failure (FOLLOW3), and nothing is read for B.
// The M26 file is not changed.
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B; the write
// is held), the counting overrides of the M26 file.
// HOW TO SEE IT FAIL: the `b_*_transport_*` mutants (B7 logs/mut_b_*.log):
// a reply that never came is taken for "nothing happened" and nothing is
// read again. The M26 file (a refusal) passes them; this file fails them.

/// [CoachToolsServer] that knows which requests have been handed back, and
/// drops the answer of the requests [dropped] names: the server has made
/// them, and the app gets a transport error instead of the answer.
class _Lost extends CoachToolsServer {
  final answered = <Sent>[];
  bool Function(Sent) dropped = (_) => false;

  @override
  void reset() {
    super.reset();
    answered.clear();
    dropped = (_) => false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.startsWith('/auth/v1/')) return super.send(request);
    final at = log.length;
    final answer = super.send(request);
    final sent = log[at];
    try {
      final response = await answer; // made: the server has answered
      if (dropped(sent)) {
        await response.stream.drain<void>();
        throw http.ClientException(
            'Connection closed before full header was received', request.url);
      }
      return response;
    } finally {
      answered.add(sent);
    }
  }
}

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
  final server = _Lost();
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

  /// The failure [origin] recorded is the transport error: no reply came.
  bool lostAt(String origin) => reported
      .any((f) => f.origin == origin && f.error is http.ClientException);

  Future<void> aba(WidgetTester t) async {
    await switchTo(t, memberB);
    await switchTo(t, memberA);
  }

  Future<void> done(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await unmountAll(t);
  }

  // ── Cancel Coach (follow3 :358) ────────────────────────────────────────────
  group('Cancel Coach, a lost reply', () {
    const coachReads = ['coach', 'relationship'];
    const planReads = ['plan', 'coaches'];
    List<int> now() => [
          for (final r in [...coachReads, ...planReads]) n(r)
        ];
    bool end(Sent s) =>
        s.table == 'coach_client_relationships' && s.method == 'PATCH';

    Future<Completer<void>> cancelHeld(WidgetTester t) async {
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
      server.dropped = end;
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

    testWidgets(
        "THE defect: A -> B -> A while the end is out, its reply lost: A's "
        'new generation reads the coach, the relationship, the plan and the '
        'coach list again', (t) async {
      final held = await cancelHeld(t);
      await aba(t);
      final before = now();
      await answer(t, held, end);
      expect(lostAt('MyCoachSection.cancelCoach'), isTrue,
          reason: 'premise: the reply was lost (a transport error)');
      expect(now(), [for (final x in before) x + 1],
          reason: 'FOLLOW3 F2, with an end that may have been stored');
      expect(find.byType(SnackBar), findsNothing);
      await done(t);
    });

    testWidgets(
        'control: A -> B while the end is out, its reply lost: nothing is '
        'read', (t) async {
      final held = await cancelHeld(t);
      await switchTo(t, memberB);
      final before = now();
      await answer(t, held, end,
          also: () => recorded('MyCoachSection.cancelCoach'));
      // B9 · REVIEW_B7 F4: as the Add habit control, the reply was lost.
      expect(lostAt('MyCoachSection.cancelCoach'), isTrue, reason: 'premise');
      expect(now(), before);
      expect(find.byType(SnackBar), findsNothing);
      await done(t);
    });
  });

  // ── Add habit (follow3 :441) ───────────────────────────────────────────────
  group('Add habit, a lost reply', () {
    bool insert(Sent s) => s.table == 'client_habits' && s.method == 'POST';
    int habitReads() => server.log
        .where((s) =>
            s.table == 'client_habits' && s.method == 'GET' && s.who == memberA)
        .length;

    Future<Completer<void>> addHeld(WidgetTester t) async {
      _watched = [liveHabitNotifierProvider];
      _page = (_) => const HabitScreen();
      await mount(t);
      await openPage(t);
      await t.tap(find.text('Add').first);
      await settleReal(t, rounds: 10);
      await t.enterText(
          find.widgetWithText(TextField, 'e.g. Morning Walk'), 'Stretch');
      await t.pump();
      server.dropped = insert;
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

    testWidgets(
        'THE defect: A -> B -> A while the save is out, its reply lost: the '
        'habits A reopened are read again', (t) async {
      final held = await addHeld(t);
      await aba(t);
      final before = habitReads();
      await answer(t, held, insert);
      expect(lostAt('AddHabitSheet.save'), isTrue,
          reason: 'premise: the reply was lost (a transport error)');
      expect(habitReads(), before + 1,
          reason: 'FOLLOW3 F3: the habit may be stored though no reply came');
      await done(t);
    });

    testWidgets(
        'control: A -> B while the save is out, its reply lost: nothing is '
        'read', (t) async {
      final held = await addHeld(t);
      await switchTo(t, memberB);
      await settleReal(t, rounds: 10);
      final before = habitReads();
      final asB = server.log.where((s) => s.who == memberB).length;
      await answer(t, held, insert, also: () => recorded('AddHabitSheet.save'));
      expect(lostAt('AddHabitSheet.save'), isTrue, reason: 'premise');
      expect(habitReads(), before);
      expect(server.log.where((s) => s.who == memberB).length, asB,
          reason: 'nothing is read for B either');
      await done(t);
    });
  });

  // ── a replaced notifier (follow3 :639) ─────────────────────────────────────
  group('a replaced notifier, a lost reply', () {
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

    final writes = <(
      String,
      ProviderListenable<Object?> Function(),
      bool Function(Sent),
      Future<Object?> Function(ProviderContainer),
      int Function(),
    )>[
      (
        'a habit tick',
        () => liveHabitNotifierProvider,
        to('habit_logs', 'POST'),
        (c) => c.read(liveHabitNotifierProvider.notifier).toggleComplete('h1'),
        gets('client_habits'),
      ),
      (
        'a habit value',
        () => liveHabitNotifierProvider,
        to('habit_logs', 'POST'),
        (c) => c.read(liveHabitNotifierProvider.notifier).updateValue('h1', 2),
        gets('client_habits'),
      ),
      (
        'a reaction',
        () => postNotifierProvider,
        to('post_reactions', 'POST'),
        (c) => c
            .read(postNotifierProvider.notifier)
            .toggleReaction('p1', ReactionType.fire),
        gets('community_posts', having: 'order='),
      ),
      (
        'a comment',
        () => postNotifierProvider,
        to('post_comments', 'POST'),
        (c) => c.read(postNotifierProvider.notifier).addComment('p1', 'Well'),
        gets('community_posts', having: 'order='),
      ),
      (
        'a new post',
        () => postNotifierProvider,
        to('community_posts', 'POST'),
        (c) => c.read(postNotifierProvider.notifier).addPost('Hello'),
        gets('community_posts', having: 'order='),
      ),
      (
        "a post's delete",
        () => postNotifierProvider,
        to('delete_own_community_content'),
        (c) => c.read(postNotifierProvider.notifier).deletePost('p1'),
        gets('community_posts', having: 'order='),
      ),
      (
        "a comment's delete",
        () => postNotifierProvider,
        to('delete_own_community_content'),
        (c) => c.read(postNotifierProvider.notifier).deleteComment('p1', 'c1'),
        gets('community_posts', having: 'order='),
      ),
      (
        'a block',
        () => postNotifierProvider,
        to('community_blocks', 'POST'),
        (c) => c.read(postNotifierProvider.notifier).blockAuthor('m-9'),
        gets('community_posts', having: 'order='),
      ),
      (
        'an unblock',
        () => postNotifierProvider,
        to('community_blocks', 'DELETE'),
        (c) => c.read(postNotifierProvider.notifier).unblock('m-9'),
        gets('community_posts', having: 'order='),
      ),
      (
        'a group join',
        () => groupNotifierProvider,
        to('community_group_members', 'POST'),
        (c) => c.read(groupNotifierProvider.notifier).joinGroup('g1'),
        gets('community_groups'),
      ),
      (
        'a group leave',
        () => groupNotifierProvider,
        to('community_group_members', 'DELETE'),
        (c) => c.read(groupNotifierProvider.notifier).leaveGroup('g1'),
        gets('community_groups'),
      ),
      (
        'a challenge join',
        () => challengeNotifierProvider,
        to('challenge_participants', 'POST'),
        (c) => c.read(challengeNotifierProvider.notifier).joinChallenge('ch-1'),
        () => n('challenges'),
      ),
    ];

    for (final (what, feed, match, call, feedReads) in writes) {
      testWidgets(
          "THE defect: A -> B -> A while $what is out, its reply lost: A's "
          'new list is read again', (t) async {
        server.dropped = match;
        _watched = [feed()];
        _page = (_) => const Scaffold();
        await mount(t);
        final held = hold(match);
        final ended = <bool>[];
        unawaited(call(live(t)).then<void>((_) => ended.add(true),
            onError: (Object _) => ended.add(false)));
        await out(t, match);
        await aba(t);
        final before = feedReads();
        await answer(t, held, match, also: () => ended.isNotEmpty);
        expect(server.answered.where(match).where(server.dropped), isNotEmpty,
            reason: 'premise: made by the server, its reply dropped (each '
                'notifier answers that in its own way: false, null, or a '
                'rethrow to the screen)');
        expect(feedReads(), before + 1,
            reason: 'the replaced notifier read nothing for its successor');
        await done(t);
      });
    }
  });
}
