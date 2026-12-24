import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/activity/presentation/activity_screen.dart';
import 'package:circle_fitness/features/admin/data/platform_settings_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_dashboard_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/challenges/data/live_challenge_service.dart';
import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart'
    show coachSubmittedCheckinsProvider;
import 'package:circle_fitness/features/coach/data/coach_relationship_service.dart';
import 'package:circle_fitness/features/coach/data/package_service.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/coach/domain/package_provider.dart';
import 'package:circle_fitness/features/coach/presentation/coach_packages_screen.dart';
import 'package:circle_fitness/features/community/domain/community_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart'
    show ownedRead;
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:circle_fitness/features/nutrition/domain/nutrition_provider.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:circle_fitness/features/vendor/data/session_service.dart';
import 'package:circle_fitness/features/vendor/domain/vendor_provider.dart';
import 'package:circle_fitness/features/vendor/presentation/event_agenda_screen.dart';
import 'package:circle_fitness/features/workout/data/models/workout_model.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/resume_workout_banner.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/in_memory_workout_session_store.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · W2 · M26-TRI-04 (TRIAGE_M26 §5): the refreshes after an
// awaited write that ran only while the widget that started it was mounted.
//
// AccountScope gives every account generation its own container and unmounts
// the old tree at a switch. A member starts a write; while it is out the
// account goes A -> B -> A; then it lands. A is signed in again, every owner
// check passes, but the screen that started the write is gone: its
// `mounted` check skipped the re-read, and what A's NEW generation had read
// before the write landed stayed until a reload. Nothing crossed accounts.
// The sites (each now `refreshForAccount(captured, owner, …)`,
// account_scope.dart, BEFORE its mounted return):
//  * Activity › Join a challenge (activity_screen.dart): the challenges;
//  * Admin › Marketplace Commission › Save (admin_dashboard_screen.dart);
//  * Coaching Packages (coach_packages_screen.dart): Delete (deleted, and
//    "matched no row"), and the editor's Save (part saved, and saved — the
//    sheet's `pop(true)` never reaches a disposed screen);
//  * Coach dashboard › Requests (coach_dashboard_screen.dart): Accept and
//    Decline, answered and failed;
//  * the Resume banner's Discard (resume_workout_banner.dart): the active
//    session (the FIX5 helper already followed the member; this one did not);
//  * the event agenda's writes (event_agenda_screen.dart): the agenda.
// Each with the A -> B control (nothing is read again, for B or as A) and a
// no-switch control (read again, as before).
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B); each
// write is a service fake that holds it; the reads are counting overrides on
// every generation's container (AccountScope.overrides).
// HOW TO SEE IT FAIL: the six lib files from cplus-run/mission26/impl/W2/
// before/ (logs/TRI04_before.log).
// M26 · W5 · REVIEW_W2 F8: `release` waits until the held write HAS gone on
// and the counted reads are still, not a fixed budget. No expected value
// changed.

/// Reads per name, per member.
final _reads = <String, Map<String, int>>{};

int _readsOf(String name, String who) => _reads[name]?[who] ?? 0;

void _count(Ref ref, String name) {
  final who = ref.watch(currentUserProvider)?.id ?? 'nobody';
  final of = _reads.putIfAbsent(name, () => {});
  of[who] = (of[who] ?? 0) + 1;
}

String? _signedIn() => Supabase.instance.client.auth.currentUser?.id;

/// The write the current test holds, and how it ends.
Completer<void>? _held;
Object? _fails;

Future<void> _land() async {
  await _held!.future;
  final e = _fails;
  if (e != null) throw e;
}

class _HeldChallenges extends LiveChallengeService {
  @override
  Future<void> joinChallenge(String challengeId) async {
    _held = Completer<void>();
    await _land();
  }
}

class _HeldSettings extends PlatformSettingsService {
  @override
  Future<double> getMarketplaceCommission() async => 0.15;

  @override
  Future<bool> setMarketplaceCommission(double rate) async {
    _held = Completer<void>();
    await _held!.future;
    return true;
  }
}

class _HeldPackages extends PackageService {
  @override
  Future<Object?> deletePackage(String id) async {
    _held = Completer<void>();
    await _land();
    return PackageRemoval.deleted;
  }

  @override
  Future<void> savePackage({
    String? id,
    required String type,
    required String name,
    required int sessions,
    required double price,
    String? description,
    String? cancellationPolicy,
  }) async {
    _held = Completer<void>();
    await _land();
  }

  @override
  Future<Map<int, ({String name, double price, String description})>>
      getSessionTiers() async => {};

  @override
  Future<void> saveSessionTiers(
      Map<int, ({String name, double price, String description})> tiers) async {
    _held = Completer<void>();
    await _land();
  }
}

class _HeldRequests extends CoachRelationshipService {
  @override
  Future<void> approveRequest(String relationshipId, String clientId,
      {String? expectedUid}) async {
    _held = Completer<void>();
    await _land();
  }

  @override
  Future<void> declineRequest(String relationshipId, String clientId,
      {String? expectedUid}) async {
    _held = Completer<void>();
    await _land();
  }
}

class _HeldStore extends InMemoryWorkoutSessionStore {
  @override
  Future<void> abandonSessions(Iterable<String> sessionIds) async {
    _held = Completer<void>();
    await _held!.future;
    await super.abandonSessions(sessionIds);
  }
}

class _HeldSessions extends SessionService {
  @override
  Future<List<Map<String, dynamic>>> getSessions(String eventId) async {
    final who = _signedIn() ?? 'nobody';
    final of = _reads.putIfAbsent('agenda', () => {});
    of[who] = (of[who] ?? 0) + 1;
    return [
      {
        'id': 's-1',
        'event_id': eventId,
        'title': 'Opening talk',
        'starts_at': null,
        'ends_at': null,
      }
    ];
  }

  @override
  Future<void> deleteSession(String sessionId) async {
    _held = Completer<void>();
    await _land();
  }
}

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    _reads.clear();
    _held = null;
    _fails = null;
    setFailureSink(reported.add);
  });
  tearDown(() {
    final h = _held;
    if (h != null && !h.isCompleted) h.complete();
    resetFailureSink();
  });

  Override counted<T>(String name, FutureProvider<T> p, T Function() value) =>
      p.overrideWith((ref) async {
        _count(ref, name);
        return value();
      });

  /// A list marked as the member's, as the real read marks it.
  Override countedOwned(
          String name,
          FutureProvider<List<Map<String, dynamic>>> p,
          List<Map<String, dynamic>> Function() value) =>
      p.overrideWith((ref) {
        _count(ref, name);
        final uid = ref.watch(currentUserProvider)?.id;
        return ownedRead(uid, () async => value());
      });

  Future<void> mount(
      WidgetTester t,
      List<Override> overrides,
      Widget Function(BuildContext, WidgetRef) base,
      Map<String, Widget Function()> pages) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 4000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(AccountScope(
        overrides: overrides, child: _App(base: base, pages: pages)));
    await settleReal(t);
    expect(find.text('BASE'), findsOneWidget, reason: 'premise');
  }

  Future<void> open(WidgetTester t, String page) async {
    await t.tap(find.text('open $page'));
    await settleReal(t);
  }

  Future<void> aba(WidgetTester t) async {
    await switchTo(t, memberB);
    await switchTo(t, memberA);
    expect(find.text('BASE'), findsOneWidget,
        reason: "premise: A's new generation, at its base page");
  }

  Future<void> heldOut(WidgetTester t) =>
      pumpUntil(t, () => _held != null, what: 'the write is out');

  /// M26 · W5 · REVIEW_W2 F8: releases the held write, then waits until it
  /// HAS gone on and the counted reads are still. Was: [settleReal] alone
  /// (5 rounds of 5 ms of real time and an 80 ms frame), with no sign that
  /// the write had gone on. Now: the same rounds, as many as it takes, until
  /// the held write's own await has resumed (a listener added after it runs
  /// after it) and five rounds in a row brought no new counted read. Never
  /// fewer rounds than [settleReal]; it fails, naming what never came.
  Future<void> release(WidgetTester t) async {
    final held = _held!;
    var resumed = false;
    unawaited(held.future.then((_) => resumed = true));
    held.complete();
    int all() =>
        _reads.values.fold(0, (n, of) => of.values.fold(n, (m, v) => m + v));
    final clock = Stopwatch()..start();
    var still = 0;
    var seen = -1;
    while (still < 5) {
      if (clock.elapsed > const Duration(seconds: 30)) {
        fail('Not settled after 30 s: the held write went on: $resumed.');
      }
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 80));
      final now = all();
      still = resumed && now == seen ? still + 1 : 0;
      seen = now;
    }
  }

  Map<String, int> snapshot(List<String> names, String who) =>
      {for (final n in names) n: _readsOf(n, who)};

  Map<String, int> plus(Map<String, int> before, int by) =>
      {for (final e in before.entries) e.key: e.value + by};

  /// THE defect, and its two controls, for one held write.
  void shapes(
    String what,
    List<String> names,
    Future<void> Function(WidgetTester) start, {
    Future<void> Function(WidgetTester)? beforeRelease,
    String? fix,
  }) {
    testWidgets(
        'THE defect: A -> B -> A while $what is out, then it lands: '
        "A's NEW generation reads ${names.join(', ')} again", (t) async {
      await start(t);
      await aba(t);
      if (beforeRelease != null) await beforeRelease(t);
      final before = snapshot(names, memberA);
      final ofB = snapshot(names, memberB);
      await release(t);
      expect(snapshot(names, memberA), plus(before, 1),
          reason: fix ??
              'M26-TRI-04: the re-read ran only while the screen that '
                  'started it was mounted (gone at the switch)');
      expect(snapshot(names, memberB), ofB, reason: 'nothing for B');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: A -> B while $what is out, then it lands: nothing is '
        'read again, for B or as A', (t) async {
      await start(t);
      await switchTo(t, memberB);
      final ofA = snapshot(names, memberA);
      final ofB = snapshot(names, memberB);
      await release(t);
      expect(snapshot(names, memberA), ofA);
      expect(snapshot(names, memberB), ofB);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets('control: no switch: $what lands, read again as before',
        (t) async {
      await start(t);
      final before = snapshot(names, memberA);
      await release(t);
      expect(snapshot(names, memberA), plus(before, 1));
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  }

  // ── Activity › Join (activity_screen.dart, `_ChallengeSection`) ──────────
  group('Activity › Join a challenge', () {
    final now = DateTime.now();
    Challenge challenge() => Challenge(
          id: 'ch-1',
          title: 'Spring Steps',
          description: 'Walk',
          type: ChallengeType.steps,
          status: ChallengeStatus.active,
          startDate: now.subtract(const Duration(days: 1)),
          endDate: now.add(const Duration(days: 10)),
          targetValue: 1000,
          unit: 'steps',
          myProgress: 0,
          participantCount: 3,
          leaderboard: const [],
          rewards: const [],
          badges: const [],
          isJoined: false,
          coachName: '',
          emoji: '👟',
        );

    final overrides = <Override>[
      currentFirstNameProvider.overrideWithValue('Sam'),
      confirmedCurrentProfileProvider.overrideWithValue(null),
      tableTickerProvider.overrideWith((ref, table) => Stream.value(0)),
      liveGroupsProvider.overrideWith((ref) async => const []),
      assignedCoachProvider.overrideWith((ref) async => null),
      todayNutritionProvider.overrideWith((ref) async => const {}),
      monthScoresProvider.overrideWith((ref) async => const []),
      weekScoresProvider.overrideWith((ref) async => const []),
      assignedWorkoutsProvider.overrideWith((ref) async => const <Workout>[]),
      programSessionStatusProvider.overrideWith((ref) async => const {}),
      nutritionGoalsProvider
          .overrideWith((ref) async => const {'calories': 2000.0}),
      liveChallengeServiceProvider.overrideWith((ref) => _HeldChallenges()),
      liveChallengesProvider.overrideWith((ref) {
        _count(ref, 'challenges');
        final uid = ref.watch(currentUserProvider)?.id;
        return ownedRead(uid, () async => [challenge()]);
      }),
    ];

    Future<void> joinHeld(WidgetTester t) async {
      await mount(t, overrides, (context, ref) {
        ref.watch(liveChallengesProvider);
        return const SizedBox.shrink();
      }, {'activity': () => const ActivityScreen()});
      await open(t, 'activity');
      final join = find.text('Join');
      await t.ensureVisible(join);
      await t.tap(join);
      await heldOut(t);
    }

    shapes('the join', const ['challenges'], joinHeld);
  });

  // ── Admin › Marketplace Commission (admin_dashboard_screen.dart) ─────────
  group('Admin › Marketplace Commission › Save', () {
    final overrides = <Override>[
      platformSettingsServiceProvider.overrideWith((ref) => _HeldSettings()),
      platformStatsProvider.overrideWith((ref) async => <String, dynamic>{}),
      recentUsersProvider.overrideWith((ref) async => const []),
      counted('commission', marketplaceCommissionProvider, () => 0.15),
    ];

    Future<void> saveHeld(WidgetTester t) async {
      await mount(t, overrides, (context, ref) {
        ref.watch(marketplaceCommissionProvider);
        return const SizedBox.shrink();
      }, {'admin': () => const AdminDashboardScreen()});
      await open(t, 'admin');
      final edit = find.text('Edit');
      await t.ensureVisible(edit);
      await t.tap(edit);
      await settleReal(t);
      await t.tap(find.text('Save'));
      await heldOut(t);
    }

    shapes('the new rate', const ['commission'], saveHeld);
  });

  // ── Coaching Packages (coach_packages_screen.dart) ───────────────────────
  group('Coaching Packages', () {
    final overrides = <Override>[
      packageServiceProvider.overrideWith((ref) => _HeldPackages()),
      coachConnectStatusProvider
          .overrideWith((ref) async => <String, dynamic>{}),
      counted(
          'packages',
          myPackagesProvider,
          () => [
                {
                  'id': 'p-1',
                  'type': 'monthly',
                  'name': 'Monthly coaching',
                  'price': 100,
                  'sessions': 0,
                  'description': '',
                },
                {
                  'id': 'p-2',
                  'type': 'bulk',
                  'name': 'Session packs',
                  'price': 0,
                  'sessions': 0,
                  'description': '',
                },
              ]),
    ];

    Future<void> mountPackages(WidgetTester t) =>
        mount(t, overrides, (context, ref) {
          ref.watch(myPackagesProvider);
          return const SizedBox.shrink();
        }, {'packages': () => const CoachPackagesScreen()});

    Future<void> menu(WidgetTester t, int card, String item) async {
      await open(t, 'packages');
      await t.tap(find.byIcon(Icons.more_horiz).at(card));
      await settleReal(t);
      await t.tap(find.text(item).last);
      await settleReal(t);
    }

    group('Delete, deleted (`_delete`)', () {
      shapes('the delete', const ['packages'], (t) async {
        await mountPackages(t);
        await menu(t, 0, 'Delete');
        await heldOut(t);
      });
    });

    group('Delete, matched no row (`_delete`, PackageNotChanged)', () {
      shapes('the delete', const ['packages'], (t) async {
        _fails = const PackageNotChanged('delete');
        await mountPackages(t);
        await menu(t, 0, 'Delete');
        await heldOut(t);
      });
    });

    group('Edit › Save package, saved (`_PackageEditor._save`)', () {
      shapes('the save', const ['packages'], (t) async {
        await mountPackages(t);
        await menu(t, 0, 'Edit');
        final save = find.text('Save package');
        await t.ensureVisible(save);
        await t.tap(save);
        await heldOut(t);
      },
          fix: "M26 · W2 (not in the triage): the sheet's `pop(true)` never "
              "reached the disposed screen's `_edit`");
    });

    group('Edit › Save session packages, part saved (`_PackageEditor._save`)',
        () {
      shapes('the save', const ['packages'], (t) async {
        _fails = const SessionTiersPartlySaved(
            saved: [4], notSaved: [8, 12, 16], cause: 'offline');
        await mountPackages(t);
        await menu(t, 1, 'Edit');
        final save = find.text('Save session packages');
        await t.ensureVisible(save);
        await t.tap(save);
        await heldOut(t);
      });
    });
  });

  // ── Coach dashboard › Requests (coach_dashboard_screen.dart) ─────────────
  group('Coach dashboard › Requests', () {
    final overrides = <Override>[
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      currentUserProfileProvider.overrideWith((ref) async => null),
      currentUserDisplayNameProvider.overrideWithValue('Coach'),
      coachNotificationsProvider.overrideWith((ref) => Stream.value(const [])),
      coachSubmittedCheckinsProvider.overrideWith((ref) async => const []),
      coachLeaderboardProvider.overrideWith((ref) async => const []),
      coachTriageSignalsProvider.overrideWith((ref) async => const []),
      coachRelServiceProvider.overrideWith((ref) => _HeldRequests()),
      countedOwned(
          'pending',
          pendingRequestsProvider,
          () => [
                {
                  'id': 'rel-1',
                  'client_id': 'cl-p',
                  'request_message': null,
                  'profile': <String, dynamic>{
                    'first_name': 'Petra',
                    'last_name': 'Quill',
                  },
                }
              ]),
      countedOwned('clients', coachClientsProvider, () => const []),
    ];

    Future<void> answerHeld(WidgetTester t, String label) async {
      await mount(t, overrides, (context, ref) {
        ref.watch(pendingRequestsProvider);
        ref.watch(coachClientsProvider);
        return const SizedBox.shrink();
      }, {'coach': () => const CoachDashboardScreen()});
      await open(t, 'coach');
      await t.tap(find.text('Requests ●').first);
      await settleReal(t);
      await t.tap(find.text(label));
      await heldOut(t);
    }

    group('Accept, answered (`_approveRequest`)', () {
      shapes('the answer', const ['pending', 'clients'],
          (t) => answerHeld(t, 'Accept'));
    });
    group('Decline, answered (`_declineRequest`)', () {
      shapes('the answer', const ['pending'], (t) => answerHeld(t, 'Decline'));
    });
    group('Accept, failed (`_approveRequest`)', () {
      shapes('the answer', const ['pending'], (t) async {
        _fails = Exception('offline');
        await answerHeld(t, 'Accept');
      });
    });
    group('Decline, failed (`_declineRequest`)', () {
      shapes('the answer', const ['pending'], (t) async {
        _fails = Exception('offline');
        await answerHeld(t, 'Decline');
      });
    });
  });

  // ── Resume banner › Discard (resume_workout_banner.dart) ─────────────────
  group('Resume banner › Discard', () {
    late _HeldStore store;

    List<Override> overrides() => [
          workoutSessionStoreProvider.overrideWithValue(store),
          activeSessionProvider.overrideWith((ref) async {
            _count(ref, 'active session');
            final uid = ref.watch(currentUserProvider)?.id;
            if (uid == null) return null;
            final open = await store.inProgressSessions(uid);
            return open.isEmpty ? null : open.first;
          }),
          completionRateProvider.overrideWith((ref) async => 0.5),
          personalRecordsProvider.overrideWith((ref) async => const []),
          loggedExerciseNamesProvider.overrideWith((ref) async => const []),
          exerciseProgressionProvider
              .overrideWith((ref, name) async => const []),
        ];

    Future<void> discardHeld(WidgetTester t) async {
      store = _HeldStore();
      store.seedSession(
          userId: memberA, workoutId: 'w-1', workoutTitle: 'Leg Day');
      await mount(t, overrides(), (context, ref) {
        ref.watch(activeSessionProvider);
        return const ResumeWorkoutBanner();
      }, const {});
      expect(find.text('Resume Workout?'), findsOneWidget, reason: 'premise');
      await t.tap(find.byIcon(Icons.close_rounded));
      await heldOut(t);
    }

    shapes('the discard', const ['active session'], discardHeld);

    testWidgets(
        "THE defect, as drawn: after A -> B -> A, A's new banner offered the "
        'discarded workout until a reload', (t) async {
      await discardHeld(t);
      await aba(t);
      expect(find.text('Resume Workout?'), findsOneWidget,
          reason: "premise: A's new generation read it before the discard "
              'landed');
      await release(t);
      expect(find.text('Resume Workout?'), findsNothing,
          reason: 'M26-TRI-04: `ref.invalidate(activeSessionProvider)` ran '
              'only `if (mounted …)`');
      await unmountAll(t);
    });
  });

  // ── Event agenda (event_agenda_screen.dart, `_write`) ────────────────────
  group('Event agenda › Delete (`_write`)', () {
    final overrides = <Override>[
      sessionServiceProvider.overrideWith((ref) => _HeldSessions()),
    ];
    const event = {'id': 'ev-1', 'title': 'Expo'};

    Future<void> mountAgenda(WidgetTester t) =>
        mount(t, overrides, (context, ref) => const SizedBox.shrink(), {
          'agenda': () => const EventAgendaScreen(event: event, canManage: true)
        });

    Future<void> deleteHeld(WidgetTester t) async {
      await mountAgenda(t);
      await open(t, 'agenda');
      expect(find.text('Opening talk'), findsOneWidget, reason: 'premise');
      await t.tap(find.byIcon(Icons.more_horiz));
      await settleReal(t);
      await t.tap(find.text('Delete').last);
      await heldOut(t);
    }

    shapes('the delete', const ['agenda'], deleteHeld,
        // A's new generation has the agenda open again (read before the
        // delete landed): an agenda nobody has open is read when opened.
        beforeRelease: (t) => open(t, 'agenda'));
  });
}

/// A member's base page, with the screens pushed as the app pushes them. A
/// router of its own per account generation: AccountScope builds this again
/// for each.
class _App extends StatefulWidget {
  const _App({required this.base, required this.pages});
  final Widget Function(BuildContext, WidgetRef) base;
  final Map<String, Widget Function()> pages;
  @override
  State<_App> createState() => _AppState();
}

class _AppState extends State<_App> {
  late final GoRouter _router = GoRouter(routes: [
    GoRoute(
        path: '/',
        builder: (_, __) => Scaffold(
            body: Consumer(
                builder: (context, ref, _) => ListView(children: [
                      const Text('BASE'),
                      widget.base(context, ref),
                      for (final page in widget.pages.keys)
                        TextButton(
                            onPressed: () => context.push('/$page'),
                            child: Text('open $page')),
                    ])))),
    for (final e in widget.pages.entries)
      GoRoute(path: '/${e.key}', builder: (_, __) => e.value()),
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
