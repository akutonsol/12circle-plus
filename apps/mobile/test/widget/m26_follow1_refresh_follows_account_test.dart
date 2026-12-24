import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/data/weekly_checkin_service.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart'
    as checkins
    show
        coachSubmittedCheckinsProvider,
        ownedRead,
        weeklyCheckinServiceProvider;
import 'package:circle_fitness/features/checkins/presentation/checkin_hub_sections.dart'
    show checkinHistoryProvider;
import 'package:circle_fitness/features/checkins/presentation/coach_checkin_review_screen.dart';
import 'package:circle_fitness/features/checkins/presentation/daily_checkin_screen.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/class_detail_screen.dart';
import 'package:circle_fitness/features/classes/presentation/coach_classes_screen.dart';
import 'package:circle_fitness/features/classes/presentation/create_class_screen.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/coach/presentation/coach_marketplace_screen.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart'
    show ownedBy;
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:circle_fitness/features/profile/domain/connected_apps.dart';
import 'package:circle_fitness/features/profile/presentation/integrations_screen.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart'
    show myScoreProvider, recentScoreEventsProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 26 · FOLLOW1: the account-switch refreshes REVIEW_W2 F2 / F3 left
// open (the TRI-04 class).
//
// AccountScope gives every account generation its own container and unmounts
// the old tree at a switch. A member starts a write; while it is out the
// account goes A -> B -> A; then it lands. A is signed in again, but the
// screen that started the write is gone: its re-read was gated on `mounted`
// (or sat behind a return value that was), and what A's NEW generation had
// read before the write landed stayed. Nothing crossed accounts. Each site
// now captures the container before the await and re-reads through
// `refreshForAccount` (account_scope.dart) ahead of any `mounted` return.
//
// For each: the THE (A -> B -> A) test, the A -> B control (nothing is read
// again, for B or as A) and the no-switch control (read again, as before).
//
// MOCKED: support/coach_tools_server.dart (real auth for A and B) holds the
// write (the review screen's write is held by a service fake); the reads are
// counting overrides on every generation's container, or, for the
// marketplace's private provider, the server's log.
// HOW TO SEE IT FAIL: the lib files from
// cplus-run/mission26/impl/FOLLOW1/before/ (logs/WIDGET_before.log).

/// Reads per name, per member.
final _reads = <String, Map<String, int>>{};

int _readsOf(String name, String who) => _reads[name]?[who] ?? 0;

void _countFor(String name, String who) {
  final of = _reads.putIfAbsent(name, () => {});
  of[who] = (of[who] ?? 0) + 1;
}

void _count(Ref ref, String name) =>
    _countFor(name, ref.watch(currentUserProvider)?.id ?? 'nobody');

/// The held write of the current test, whether it has reached its hold, and
/// whether its answer has been handed to the app.
Completer<void>? _held;
bool Function() _out = () => false;
bool Function() _answered = () => false;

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

/// The review reply, held by the service; how it ends.
bool _reviewSaved = true;

class _HeldReview implements WeeklyCheckinService {
  @override
  Future<List<Map<String, dynamic>>> getSubmittedCheckinsForCoach() async => [
        for (final (id, first) in [('ck-a', 'Amara'), ('ck-b', 'Tomas')])
          {
            'id': id,
            'week_number': 14,
            'status': 'submitted',
            'user_profiles': {'first_name': first, 'last_name': 'Osei'},
          }
      ];

  @override
  Future<bool> submitCoachFeedback({
    required String checkinId,
    required String message,
    required List<String> recommendations,
    required String coachName,
  }) async {
    final held = _held = Completer<void>();
    var returned = false;
    _out = () => true;
    _answered = () => returned;
    await held.future;
    returned = true;
    return _reviewSaved;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

FitnessClass _class({bool booked = false}) => FitnessClass(
      id: 'c-1',
      title: 'Kettlebell Complexes',
      description: 'Full-body kettlebell complexes.',
      category: ClassCategory.strength,
      status: ClassStatus.upcoming,
      startTime: DateTime.now().add(const Duration(days: 2)),
      durationMinutes: 45,
      capacity: 12,
      bookedCount: 3,
      waitlistCount: 0,
      instructor:
          ClassInstructor(id: 'i1', name: 'Nadia', role: 'coach', rating: 4.9),
      location: 'Studio 2',
      isVirtual: false,
      isBooked: booked,
      isWaitlisted: false,
      tags: const [],
    );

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
    _held = null;
    _out = () => false;
    _answered = () => false;
    _reviewSaved = true;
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
      pumpUntil(t, () => _out(), what: 'the write is out');

  /// The server holds A's next [method] on [table] (with [where], if given).
  void holdWrite(String method, String table, {bool Function(Sent)? where}) {
    bool match(Sent s) =>
        s.method == method &&
        s.table == table &&
        s.who == memberA &&
        (where?.call(s) ?? true);
    _held = server.hold(match);
    _out = () => server.log.any(match);
    _answered = () => server.answered.any(match);
  }

  int counts() =>
      _reads.values.fold(0, (n, of) => of.values.fold(n, (m, v) => m + v));

  /// Releases the held write, then waits until it HAS gone on, its answer has
  /// been handed to the app, and the counted reads and the server's log are
  /// still.
  Future<void> release(WidgetTester t) async {
    final held = _held!;
    var resumed = false;
    unawaited(held.future.then((_) => resumed = true));
    held.complete();
    final clock = Stopwatch()..start();
    var still = 0;
    var seen = '';
    while (still < 8) {
      if (clock.elapsed > const Duration(seconds: 30)) {
        fail('Not settled after 30 s: the held write went on: $resumed, '
            'answered: ${_answered()}.');
      }
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 80));
      final now = '${counts()}/${server.log.length}';
      still = resumed && _answered() && now == seen ? still + 1 : 0;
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
    void Function()? count,
    Future<void> Function(WidgetTester)? sameGeneration,
  }) {
    // [count]: fills `_reads` from the server's log, where no override can.
    testWidgets(
        'THE defect: A -> B -> A while $what is out, then it lands: '
        "A's NEW generation reads ${names.join(', ')} again", (t) async {
      await start(t);
      await aba(t);
      if (beforeRelease != null) await beforeRelease(t);
      count?.call();
      final before = snapshot(names, memberA);
      final ofB = snapshot(names, memberB);
      expect(before.values, everyElement(greaterThan(0)),
          reason: "premise: A's new generation had read them");
      await release(t);
      count?.call();
      expect(snapshot(names, memberA), plus(before, 1),
          reason: 'the re-read ran only while the screen that started the '
              'write was mounted (gone at the switch)');
      expect(snapshot(names, memberB), ofB, reason: 'nothing for B');
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets(
        'control: A -> B while $what is out, then it lands: nothing is '
        'read again, for B or as A', (t) async {
      await start(t);
      await switchTo(t, memberB);
      count?.call();
      final ofA = snapshot(names, memberA);
      final ofB = snapshot(names, memberB);
      await release(t);
      count?.call();
      expect(snapshot(names, memberA), ofA);
      expect(snapshot(names, memberB), ofB);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });

    testWidgets('control: no switch: $what lands, read again once', (t) async {
      await start(t);
      count?.call();
      final before = snapshot(names, memberA);
      await release(t);
      count?.call();
      expect(snapshot(names, memberA), plus(before, 1));
      if (sameGeneration != null) await sameGeneration(t);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  }

  // ── Coach dashboard › Notifications sheet ────────────────────────────────
  group('Notifications sheet', () {
    Map<String, dynamic> notice(String id) => {
          'id': id,
          'recipient_id': memberA,
          'title': 'New client $id',
          'body': 'Jo signed up',
          'read': false,
          'created_at': DateTime.now().toUtc().toIso8601String(),
        };

    final overrides = <Override>[
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      currentUserProfileProvider.overrideWith((ref) async => null),
      currentUserDisplayNameProvider.overrideWithValue('Coach'),
      checkins.coachSubmittedCheckinsProvider
          .overrideWith((ref) async => const []),
      coachLeaderboardProvider.overrideWith((ref) async => const []),
      coachTriageSignalsProvider.overrideWith((ref) async => const []),
      pendingRequestsProvider.overrideWith((ref) async => const []),
      coachClientsProvider.overrideWith((ref) async => const []),
      coachNotificationsProvider.overrideWith((ref) {
        _count(ref, 'notifications');
        final uid = ref.watch(currentUserProvider)?.id;
        return Stream.value(ownedBy(uid, [notice('n-1')]));
      }),
    ];

    Future<void> openSheet(WidgetTester t) async {
      await mount(t, overrides, (context, ref) {
        ref.watch(coachNotificationsProvider);
        return const SizedBox.shrink();
      }, {'coach': () => const CoachDashboardScreen()});
      await open(t, 'coach');
      await t.tap(find.byIcon(Icons.notifications_outlined));
      await settleReal(t, rounds: 8);
      expect(find.text('New client n-1'), findsOneWidget, reason: 'premise');
    }

    Future<void> act(WidgetTester t, String method, Finder control) async {
      await openSheet(t);
      holdWrite(method, 'notifications');
      await t.tap(control);
      await heldOut(t);
    }

    group('mark one read (`_markRead`)', () {
      shapes('the mark', const ['notifications'],
          (t) => act(t, 'PATCH', find.text('New client n-1')));
    });
    group('Mark all read (`_markAllRead`)', () {
      shapes('the mark', const ['notifications'],
          (t) => act(t, 'PATCH', find.text('Mark all read')));
    });
    group('Mark all read, no row changed (`_run`)', () {
      shapes('the answer', const ['notifications'], (t) async {
        server.zeroRows = (s) => s.table == 'notifications';
        await act(t, 'PATCH', find.text('Mark all read'));
      });
    });
    group('Clear all (`_clearAll`)', () {
      shapes('the delete', const ['notifications'],
          (t) => act(t, 'DELETE', find.text('Clear all')));
    });
    group('swipe delete (`_confirmDelete`)', () {
      shapes('the delete', const ['notifications'], (t) async {
        await openSheet(t);
        holdWrite('DELETE', 'notifications');
        await t.drag(find.text('New client n-1'), const Offset(-900, 0));
        await settleReal(t, rounds: 8);
        await heldOut(t);
      }, sameGeneration: (t) async {
        expect(find.text('New client n-1'), findsNothing,
            reason: 'the confirmed delete took the row off the sheet');
      });
    });

    testWidgets('control: A -> B -> A, the mark fails: nothing is read again',
        (t) async {
      server.failing = (s) => s.method == 'PATCH';
      await act(t, 'PATCH', find.text('Mark all read'));
      await aba(t);
      final before = _readsOf('notifications', memberA);
      await release(t);
      expect(reported.map((f) => f.origin),
          anyElement(startsWith('CoachNotificationsSheet.')),
          reason: 'premise: the app took the failed answer');
      expect(_readsOf('notifications', memberA), before);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });

  // ── Weekly check-in (daily_checkin_screen.dart, `_submit`) ───────────────
  group('Weekly check-in submit', () {
    const names = ['history', 'today', 'week', 'score', 'events'];
    final overrides = <Override>[
      assignedCoachProvider.overrideWith((ref) async => null),
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      checkinHistoryProvider.overrideWith((ref) async {
        _count(ref, 'history');
        return const [];
      }),
      counted('today', todayScoreProvider, () => const <String, dynamic>{}),
      counted('week', weekScoresProvider, () => const <Map<String, dynamic>>[]),
      counted('score', myScoreProvider, () => null),
      counted('events', recentScoreEventsProvider,
          () => const <Map<String, dynamic>>[]),
    ];

    Future<void> submitHeld(WidgetTester t) async {
      await mount(t, overrides, (context, ref) {
        ref.watch(checkinHistoryProvider);
        ref.watch(todayScoreProvider);
        ref.watch(weekScoresProvider);
        ref.watch(myScoreProvider);
        ref.watch(recentScoreEventsProvider);
        return const SizedBox.shrink();
      }, {'checkin': () => const DailyCheckinScreen()});
      await open(t, 'checkin');
      final submit = find.text('Submit Check-In');
      await t.ensureVisible(submit);
      await settleReal(t);
      holdWrite('POST', 'weekly_checkins');
      await t.tap(submit);
      await heldOut(t);
    }

    shapes('the save', names, submitHeld);

    testWidgets('control: A -> B -> A, the save fails: nothing is read again',
        (t) async {
      server.failing =
          (s) => s.method == 'POST' && s.table == 'weekly_checkins';
      await submitHeld(t);
      await aba(t);
      final before = snapshot(names, memberA);
      await release(t);
      expect(reported.map((f) => f.origin),
          contains('WeeklyCheckinService.submitWeeklyCheckin'),
          reason: 'premise: the app took the failed answer');
      expect(snapshot(names, memberA), before);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });

  // ── Coach check-in review (`_submit`) ────────────────────────────────────
  group('Coach check-in review send', () {
    final overrides = <Override>[
      currentUserDisplayNameProvider.overrideWithValue('Coach Nadia'),
      checkins.weeklyCheckinServiceProvider.overrideWithValue(_HeldReview()),
      checkins.coachSubmittedCheckinsProvider.overrideWith((ref) {
        _count(ref, 'queue');
        return checkins.ownedRead(ref
            .watch(checkins.weeklyCheckinServiceProvider)
            .getSubmittedCheckinsForCoach);
      }),
    ];

    Future<void> sendHeld(WidgetTester t) async {
      await mount(t, overrides, (context, ref) {
        ref.watch(checkins.coachSubmittedCheckinsProvider);
        return const SizedBox.shrink();
      }, {'review': () => const CoachCheckinReviewScreen()});
      await open(t, 'review');
      expect(find.text('Amara Osei'), findsOneWidget, reason: 'premise');
      await t.enterText(find.byType(TextField).first, 'Keep going.');
      await t.pump();
      final send = find.text('Send and open next');
      await t.ensureVisible(send);
      await settleReal(t);
      await t.tap(send);
      await heldOut(t);
    }

    shapes('the reply', const ['queue'], sendHeld, sameGeneration: (t) async {
      expect(find.text('Tomas Osei'), findsOneWidget,
          reason: 'the next of the queue as it was before the re-read');
    });

    testWidgets('control: A -> B -> A, the send fails: nothing is read again',
        (t) async {
      _reviewSaved = false;
      await sendHeld(t);
      await aba(t);
      final before = _readsOf('queue', memberA);
      await release(t);
      expect(_answered(), isTrue,
          reason: 'premise: the service handed the app its failure');
      expect(_readsOf('queue', memberA), before);
      expect(t.takeException(), isNull);
      await unmountAll(t);
    });
  });

  // ── Coach marketplace (`_requestCoach`) ──────────────────────────────────
  group('Request to Connect', () {
    /// The screen's own status read (its provider is private).
    bool statusRead(Sent s) =>
        s.method == 'GET' &&
        s.table == 'coach_client_relationships' &&
        s.query.contains('select=coach_id');

    void countStatus() {
      _reads['status'] = {
        for (final who in [memberA, memberB])
          who: server.log.where((s) => statusRead(s) && s.who == who).length
      };
    }

    Future<void> requestHeld(WidgetTester t,
        {required String method, bool refused = false}) async {
      server.answers['marketplace_coaches'] = [
        {'id': 'coach-1', 'first_name': 'Nadia', 'last_name': 'Cole'}
      ];
      await mount(t, const [], (context, ref) => const SizedBox.shrink(),
          {'market': () => const CoachMarketplaceScreen()});
      await open(t, 'market');
      final request = find.text('Request to Connect');
      await t.ensureVisible(request);
      await settleReal(t);
      if (refused) {
        // Theirs already, by the time the request looks.
        server.tables['coach_client_relationships'] = [
          {'coach_id': 'coach-1', 'client_id': memberA, 'status': 'active'}
        ];
      }
      holdWrite(method, 'coach_client_relationships',
          where: (s) => !statusRead(s));
      await t.tap(request);
      await heldOut(t);
    }

    group('sent', () {
      shapes('the request', const ['status'],
          (t) => requestHeld(t, method: 'POST'),
          beforeRelease: (t) => open(t, 'market'), count: countStatus);
    });
    group('refused: already their coach', () {
      shapes('the look-up', const ['status'],
          (t) => requestHeld(t, method: 'GET', refused: true),
          beforeRelease: (t) => open(t, 'market'), count: countStatus);
    });
  });

  // ── Class detail (`_book`, and Cancel place) ─────────────────────────────
  group('Class detail', () {
    final overrides = <Override>[
      liveClassesFromDbProvider.overrideWith((ref) async {
        ref.watch(refreshClassesProvider);
        _count(ref, 'classes');
        return const [];
      }),
    ];

    Future<void> openClass(WidgetTester t, {required bool booked}) async {
      await mount(t, overrides, (context, ref) {
        ref.watch(liveClassesFromDbProvider);
        return TextButton(
            onPressed: () {
              ref.read(selectedClassProvider.notifier).state =
                  _class(booked: booked);
              context.push('/class');
            },
            child: const Text('this class'));
      }, {'class': () => const ClassDetailScreen()});
      await t.tap(find.text('this class'));
      await settleReal(t, rounds: 20);
    }

    Future<void> tapIn(WidgetTester t, String label) async {
      await t.ensureVisible(find.text(label));
      await settleReal(t);
      await t.tap(find.text(label));
      await settleReal(t);
    }

    group('Book Class (`_book`)', () {
      shapes('the booking', const ['classes'], (t) async {
        await openClass(t, booked: false);
        holdWrite('POST', 'class_bookings');
        await tapIn(t, 'Book Class');
        await heldOut(t);
      });
    });
    group('Cancel place (`onCancel`)', () {
      shapes('the cancel', const ['classes'], (t) async {
        await openClass(t, booked: true);
        await tapIn(t, 'Cancel place'); // opens the confirm step
        holdWrite('PATCH', 'class_bookings');
        await tapIn(t, 'Cancel place');
        await heldOut(t);
      }, sameGeneration: (t) async {
        expect(find.text('BASE'), findsOneWidget,
            reason: 'the cancel still returns to the list');
      });
    });
  });

  // ── Create class (create_class_screen.dart, `_save`) ─────────────────────
  group('Publish Class', () {
    final overrides = <Override>[
      liveClassesFromDbProvider.overrideWith((ref) async {
        ref.watch(refreshClassesProvider);
        _count(ref, 'classes');
        return const [];
      }),
    ];

    Future<void> publishHeld(WidgetTester t) async {
      await mount(t, overrides, (context, ref) {
        ref.watch(liveClassesFromDbProvider);
        return const SizedBox.shrink();
      }, {'mine': () => const CoachClassesScreen()});
      await open(t, 'mine');
      await t.tap(find.text('New Class'));
      await settleReal(t, rounds: 10);
      expect(find.byType(CreateClassScreen), findsOneWidget, reason: 'premise');
      await t.enterText(find.byType(TextField).first, 'Morning Yoga');
      await t.pump();
      final publish = find.text('Publish Class');
      await t.ensureVisible(publish);
      await settleReal(t);
      holdWrite('POST', 'classes');
      await t.tap(publish);
      await heldOut(t);
    }

    shapes('the class', const ['classes'], publishHeld,
        sameGeneration: (t) async {
      expect(find.byType(CreateClassScreen), findsNothing,
          reason: 'the form still closes');
      expect(find.text('My Classes'), findsOneWidget);
    });
  });

  // ── Connected apps (integrations_screen.dart, `_toggleConnect`) ──────────
  // Disconnect is the only write a tap reaches (M21 · G-03).
  // The no-switch test is not a BASE control here: the screen never re-read
  // the count itself (only Profile's route return did, not Settings'), so on
  // BASE it fails too.
  group('Disconnect an app', () {
    final overrides = <Override>[
      counted('connected', connectedAppsCountProvider, () => 1),
    ];

    Future<void> disconnectHeld(WidgetTester t) async {
      server.tables['user_integrations'] = [
        {'user_id': memberA, 'provider': 'spotify', 'connected': true}
      ];
      await mount(t, overrides, (context, ref) {
        ref.watch(connectedAppsCountProvider);
        return const SizedBox.shrink();
      }, {'apps': () => const IntegrationsScreen()});
      await open(t, 'apps');
      final pill = find.text('Connected');
      await t.ensureVisible(pill);
      await settleReal(t);
      holdWrite('PATCH', 'user_integrations');
      await t.tap(pill);
      await heldOut(t);
    }

    shapes('the disconnect', const ['connected'], disconnectHeld);
  });
}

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
