// No backend. M32 CN-3 · walkthrough journeys 7 (workout execution) and 8
// (workout completion), driven on the device through the real screens.
//
// NO BACKEND, NO NETWORK, NO CREDENTIALS. Supabase points at an unroutable
// address (http://127.0.0.1:1) and every request is answered in memory by the
// CN-1 two-actor fake (test/journeys/m32_cn1_backend.dart, imported as is: QA's
// rules through 192, two actors, server triggers). Tables CN-1 does not model
// are answered EMPTY here by [_Edge] (a read returns no rows; a write is taken
// and echoed) and every such request is printed as `M19DEV STATE lenient …`.
// FAIL-CLOSED: each test declares the exact lenient requests it may make
// (`METHOD table:actor`, [_declaredLenient]) and the exact RPCs
// (`RPC name:actor`, [_declaredRpcs]); teardown fails on a lenient request
// to any other table, method or actor, and on an RPC of any other name or
// actor (CN-1 answers RPCs `null` for anyone, so they are pinned too).
// Declared lenient: the imperial test `GET ai_insights`, `GET
// custom_exercises` and `POST workout_logs`, all as ClientC; the metric test
// `GET ai_insights` and `GET custom_exercises` as ClientD. Declared RPCs:
// `award_points` and `penalize_points`, as the test's own client. Only the
// `workout_logs` write is relied on (see NOT HERMETIC). Requests to tables
// CN-1 models are judged by CN-1's emulated rules, not pinned per request;
// Edge Functions, storage and any other path are refused by CN-1 and fail
// teardown through `unsupported`.
// Google Fonts runtime fetching is switched off, so the platform font is used
// (no font download).
// Dev defines only: run with `--dart-define-from-file=dart_defines/dev.json`.
//
// TIME ZONE: the run MUST use America/Jamaica (UTC-5, no DST). Set the AVD's
// time zone before the run. The imperial test fails at its start, naming the
// zone, on a device at or east of UTC; every run prints the device's offset
// as `M19DEV STATE tz offset=…`. Even in Jamaica, J8's history date tells a
// local date from a UTC one only from 19:00 local (logged as
// `j08 history date discriminates=…`); J11's seeded history proves it at any
// hour.
//
//   flutter test integration_test/beta_j07_j08_workout_device_test.dart \
//     -d emulator-5554 --dart-define-from-file=dart_defines/dev.json
//
// STATUS: AUTHORED, UNRUN ON A DEVICE (M32 CN-3). Running it is a separate,
// owner-authorized NEEDS-DEVICE step.
//
// Source: docs/WEEK1_ACCEPTANCE_WALKTHROUGH.md §7 (lines 98-103) and §8
// (lines 105-109). Each step below names the PASS item it covers.
//
// COVERED HERE (hermetic, real screens):
//   J7 "Home → Begin session": the Today card's own rule (`homeSession` over
//      `assignedWorkoutsProvider`) and Home's own Begin handler
//      (home_screen.dart:1199-1217: `selectWorkoutForZone` then
//      `go('/active-workout')`), on a STAND-IN Home (see [_HomeStandIn]); the
//      real Workout Zone (ActiveWorkoutScreen) after it.
//   J7 "log sets (lb by default, kg if the profile is metric)" / "loads read in
//      the member's unit, never 61.23496995kg": the Zone's own set row after
//      Log set, for an imperial member ("135" + "lb") and a metric one
//      ("61.2" + "kg"); the stored load is kg.
//   J7 "the resume banner appears only for a session left in progress": the
//      real ResumeWorkoutBanner — absent before a session, present after Leave
//      For Now, absent after the finish.
//   J8 "summary": the real WorkoutCompleteDialog, raised only after the
//      session row is `completed` on the (fake) server, counting 1 set.
//   J8 "history shows it under today's local date": the real
//      WorkoutHistoryScreen — the session's title, today's LOCAL date, and the
//      expanded set in the member's unit ("135 lb").
//   J8 "CoachA's open dashboard shows the completion without reopening": the
//      coach's dashboard PROVIDER (`clientWorkoutLogsProvider`, held open on
//      the coach's own container) re-read by the workout_sessions tick alone.
//      The coach dashboard SCREEN is not mounted (it reads tables the fake
//      does not model).
//
// NOT HERMETIC (left for the live QA walkthrough, and why):
//   * J7 "each exercise's info shows form/steps where the library covers it":
//     the exercise library is QA content; the fake answers it empty.
//   * J8 "a PR appears only from confirmed sets": PR detection is the server's
//     (detect_pr_on_set_log, 056; timing 129:130-133), not emulated.
//   * J8 the finish's `workout_logs` row and the points (`daily_scores`,
//     refused by CN-1 as a best-effort side effect; OD-22 undecided): the
//     `workout_logs` write is answered as saved by [_Edge], so "summary only
//     when saved" is proven here for the session row only.
//   * J8 the coach dashboard as drawn, on a second phone, within seconds:
//     needs two real accounts and realtime (live walkthrough).
//   * The real Home screen (its other cards read unmodelled tables).
//   * OD-80 (system Back on the summary) is undecided and not asserted.

import 'dart:convert';

import 'package:circle_fitness/core/theme/twelve_circle_theme.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show clientWorkoutLogsProvider;
import 'package:circle_fitness/features/home/domain/home_session_card.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart'
    show assignedWorkoutsProvider;
import 'package:circle_fitness/features/workout/presentation/active_workout_screen.dart';
import 'package:circle_fitness/features/workout/presentation/resume_workout_banner.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/set_tracker_row.dart';
import 'package:circle_fitness/features/workout/presentation/workout_history_screen.dart';
import 'package:circle_fitness/features/workout/presentation/zone_entry.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../test/journeys/m32_cn1_backend.dart' hide Row;
import 'm19_device_support.dart';

// ── The no-backend edge ──────────────────────────────────────────────────────

/// Forwards every request CN-1 models to it, unchanged. A table CN-1 does
/// not model (and does not deliberately refuse) is answered empty instead of
/// 501, so a screen's side reads (library, scores, feedback) do not stop the
/// journey; each one is recorded in [lenient] and printed.
class _Edge extends http.BaseClient {
  _Edge(this.backend);
  final CnBackend backend;
  final lenient = <String>[];

  /// `RPC name:actor` of every RPC request, recorded here before CN-1 sees it
  /// (CN-1 logs an RPC made while "offline" without its actor), so every RPC
  /// attempt is held to the test's declared RPC set (teardown).
  final rpcs = <String>[];
  int _ids = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest r) async {
    final path = r.url.path;
    if (path.startsWith('/rest/v1/rpc/')) {
      final line =
          'RPC ${path.substring('/rest/v1/rpc/'.length)}:${CnBackend.who(r)}';
      rpcs.add(line);
      mark('STATE rpc $line${backend.offline ? ' (offline)' : ''}');
    }
    if (path.startsWith('/rest/v1/') && !path.startsWith('/rest/v1/rpc/')) {
      final t = path.substring('/rest/v1/'.length);
      if (!CnBackend.modelled.contains(t) &&
          !CnBackend.refusedSideEffects.contains(t)) {
        final write = r.method != 'GET' && r.method != 'HEAD';
        // Recorded BEFORE the offline refusal, so a write attempted while
        // "offline" is still held to the test's declared set (teardown).
        final line = '${r.method} $t:${CnBackend.who(r)}';
        lenient.add(line);
        final off = backend.offline && write;
        mark('STATE lenient $line${off ? ' (offline)' : ''}');
        if (backend.offline && write) {
          throw http.ClientException('Connection failed (offline)', r.url);
        }
        return _empty(r, t, write);
      }
    }
    return backend.send(r);
  }

  http.StreamedResponse _empty(http.BaseRequest r, String t, bool write) {
    final one = r.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    if (!write) {
      if (r.method == 'HEAD') {
        return http.StreamedResponse(const Stream.empty(), 200,
            request: r, headers: {'content-range': '*/0'});
      }
      return _json(one ? null : const <Object?>[], 200, r);
    }
    if (r.url.queryParameters['select'] == null) {
      return http.StreamedResponse(const Stream.empty(), 201, request: r);
    }
    final body = r is http.Request && r.body.isNotEmpty ? jsonDecode(r.body) : {};
    final rows = [
      for (final m in (body is List ? body : [body]))
        {'id': '$t-edge-${++_ids}', ...Map<String, dynamic>.from(m as Map)}
    ];
    return _json(one ? rows.first : rows, 201, r);
  }

  static http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

class _MemoryStore extends GotrueAsyncStorage {
  final Map<String, String> _m = {};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

// ── Journey data ─────────────────────────────────────────────────────────────

late CnBackend backend;
late _Edge _edge;
final _devices = <Device>[];

const _days = [
  'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'
];
const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
];

/// 135 lb, as a set row stores it (kg) — the walkthrough's own example.
const _kgFor135lb = 61.23496995;

/// Two exercises of three sets each (CN-1's week 1).
const _totalSets = 6;

Device _device(String uid) {
  final d = Device(backend, uid);
  _devices.add(d);
  return d;
}

/// The relationship J5 leaves behind, as the server holds it (J5 is not in
/// this subset; CN-1 walks it).
void _seedActiveCoach(String coach, String client) =>
    backend.serverInsert('coach_client_relationships', {
      'coach_id': coach,
      'client_id': client,
      'status': 'active',
      'initiated_by': 'client',
      'activated_at': backend.now(),
    });

/// J6 (not in this subset) through the coach's own service, as CN-1 does:
/// one training day on TODAY's weekday, a loaded exercise (135 lb, 90 s rest)
/// and a bodyweight one. Signed in as [coach] on return.
Future<void> _buildAndAssign(Device coach, String client) async {
  await backend.turn(coach);
  final day0 = DateTime.now();
  final svc = CoachProgramService();
  final program =
      await svc.createProgram({'name': 'Beta week 1', 'duration_weeks': 4});
  await svc.addWorkoutToProgram(program['id'] as String, {
    'title': 'Lower body A',
    'week_number': 1,
    'day_of_week': _days[day0.weekday - 1],
    'sort_order': day0.weekday - 1,
    'estimated_minutes': 45,
    'exercises': [
      {
        'exercise_instance_id': 'ex-squat',
        'name': 'Back Squat',
        'sets': 3,
        'reps': 8,
        'weight_kg': _kgFor135lb,
        'rest_seconds': 90,
      },
      {
        'exercise_instance_id': 'ex-plank',
        'name': 'Plank',
        'sets': 3,
        'reps': 10,
        'weight_kg': null,
        'rest_seconds': null,
      },
    ],
  });
  await svc.assignProgram(program['id'] as String, client);
  await settle();
}

String _localDay(DateTime d) => '${_months[d.month - 1]} ${d.day}, ${d.year}';

// ── Stand-in Home ────────────────────────────────────────────────────────────

/// STAND-IN for Home: the real ResumeWorkoutBanner, and the Today card's own
/// rule and Begin handler copied from home_screen.dart:1199-1217
/// (`homeSession(ref.watch(assignedWorkoutsProvider))`, then
/// `selectWorkoutForZone(ref, w)` and `context.go('/active-workout')`). The
/// real Home also offers Begin with no session (it then goes to /train); this
/// stand-in draws the button only when there is a session to begin.
class _HomeStandIn extends ConsumerWidget {
  const _HomeStandIn();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = homeSession(ref.watch(assignedWorkoutsProvider));
    return ListView(children: [
      const ResumeWorkoutBanner(),
      Padding(
        padding: const EdgeInsets.all(16),
        child: Text(session.title ?? session.emptyLine),
      ),
      if (session.canBegin)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: ElevatedButton(
            onPressed: () async {
              final w = session.workout!;
              await selectWorkoutForZone(ref, w);
              if (!context.mounted) return;
              context.go('/active-workout');
            },
            child: const Text(HomeSession.beginLabel),
          ),
        ),
    ]);
  }
}

// ── Driver helpers ───────────────────────────────────────────────────────────

/// The client's app: the shell, the stand-in Home, the real Zone and the real
/// history screen, on the client's own container.
Future<GoRouter> _mountClient(WidgetTester t, Device client) async {
  final router = GoRouter(initialLocation: '/home', routes: [
    ShellRoute(builder: (_, __, child) => Scaffold(body: child), routes: [
      GoRoute(path: '/home', builder: (_, __) => const _HomeStandIn()),
      GoRoute(
          path: '/active-workout',
          builder: (_, __) => const ActiveWorkoutScreen()),
      GoRoute(
          path: '/workout-history',
          builder: (_, __) => const WorkoutHistoryScreen()),
    ]),
  ]);
  addTearDown(router.dispose);
  await t.pumpWidget(UncontrolledProviderScope(
    container: client.container,
    child: MaterialApp.router(
        theme: TwelveCircleTheme.theme, routerConfig: router),
  ));
  await t.pump();
  return router;
}

/// Unmounts the app (one phone at a time: the next actor signs in after).
Future<void> _unmount(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  await t.pump(const Duration(seconds: 1));
}

Future<void> _until(WidgetTester t, String what, bool Function() done,
    {int seconds = 45}) async {
  final ok = await waitFor(t, done, timeout: Duration(seconds: seconds));
  mark('STATE wait "$what" ok=$ok');
  expect(ok, isTrue, reason: 'timed out waiting for: $what');
}

Future<void> _tap(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await t.pump(const Duration(milliseconds: 300));
  await t.tap(f);
  await t.pump(const Duration(milliseconds: 300));
}

/// A finder scoped to the open dialog. A dialog route is not opaque, so the
/// page under it stays on stage; a label the page could also show must be
/// found inside the dialog, or `ensureVisible`/`tap` meet two widgets.
Finder _inDialog(Finder f) =>
    find.descendant(of: find.byType(Dialog), matching: f);

Future<void> _warmUpIfAsked(WidgetTester t) async {
  final warm = _inDialog(find.textContaining('Warmed Up'));
  // QA F6(b): up to 15 s (was 8) for the warm-up dialog to come up.
  await waitFor(t, () => warm.evaluate().isNotEmpty,
      timeout: const Duration(seconds: 15));
  if (warm.evaluate().isNotEmpty) {
    await _tap(t, warm.first);
    mark('STATE warm-up acknowledged');
  }
}

Finder _row(int i) => find.byType(SetTrackerRow).at(i);
Finder _inRow(int i, Finder f) => find.descendant(of: _row(i), matching: f);

/// The Zone for today's workout, entered through the stand-in's Begin.
///
/// QA F6(a): the Zone is a lazy ListView, so the second exercise's rows are
/// built only if they fall inside the viewport plus its cache; on a small or
/// large-text screen they may not be. The wait asks only for the first
/// exercise's three rows (row 0 is the one every later step uses) and logs
/// how many were built. The set total the Finish label shows comes from the
/// session's data, not from built rows, and is asserted there.
Future<void> _beginFromHome(WidgetTester t) async {
  await _until(t, 'Home offers today\'s workout',
      () => shown('Lower body A') && shown(HomeSession.beginLabel));
  await _tap(t, find.text(HomeSession.beginLabel));
  await _warmUpIfAsked(t);
  await _until(t, 'the Zone shows the first exercise\'s set rows',
      () => find.byType(SetTrackerRow).evaluate().length >= 3);
  mark('STATE zone rows built=${find.byType(SetTrackerRow).evaluate().length}');
}

/// Log set on row 0 (Back Squat, set 1), fields left empty: the prescription
/// (135 lb) is what is logged (set_tracker_row.dart:206-231).
Future<void> _logFirstSet(WidgetTester t) async {
  await _tap(t, _inRow(0, find.bySemanticsLabel('Log set')));
  await _until(
      t,
      'set 1 stored and confirmed',
      () => backend
          .rows('workout_set_logs')
          .any((r) => r['completed'] == true && r['set_number'] == 1));
}

/// The lenient requests (`METHOD table:actor`, as [_Edge] records them) this
/// test is DECLARED to make. Set at the start of each test; teardown fails on
/// any lenient read or write outside it (another table, another method or
/// another actor), so a load-bearing read moved to an unmodelled table, or an
/// unexpected write, cannot pass silently (QA F3 / security #2: fail-closed).
/// A declared entry need not occur; the journey asserts what it relies on.
Set<String> _declaredLenient = const {};

/// The RPCs (`RPC name:actor`) this test is DECLARED to make, pinned as the
/// lenient tables are (security CN-3 r2 #1). CN-1 answers every RPC but
/// `client_plan` with 200 `null` for any actor, so without this pin an RPC
/// made as the wrong account, or a new one, would pass. Teardown fails on
/// any RPC outside the set (another name or another actor), including one
/// attempted while "offline". A declared entry need not occur; nothing
/// asserted relies on an RPC's answer.
Set<String> _declaredRpcs = const {};

void _expectLenientDeclared() {
  final seen = _edge.lenient.toSet();
  final undeclared = seen.difference(_declaredLenient);
  mark('STATE lenient declared=${_declaredLenient.toList()..sort()} '
      'seen=${seen.toList()..sort()} undeclared=${undeclared.toList()..sort()}');
  expect(undeclared, isEmpty,
      reason: 'a request to a table CN-1 does not model was answered by the '
          'lenient edge but is not in this test\'s declared set: model the '
          'table in CN-1 or declare it here, deliberately');
}

/// Every RPC seen: CN-1's own `RPC …` records and the edge's (which also
/// holds those attempted offline), against [_declaredRpcs].
void _expectRpcsDeclared() {
  final seen = {
    ...backend.calls.where((c) => c.startsWith('RPC ')),
    ..._edge.rpcs,
  };
  final undeclared = seen.difference(_declaredRpcs);
  mark('STATE rpc declared=${_declaredRpcs.toList()..sort()} '
      'seen=${seen.toList()..sort()} undeclared=${undeclared.toList()..sort()}');
  expect(undeclared, isEmpty,
      reason: 'an RPC (answered by CN-1 whatever its name or caller) is not '
          'in this test\'s declared RPC set: declare it here, deliberately, '
          'from the lib code that makes it');
}

/// The device's zone, as a STATE line (QA F2). The run must use
/// America/Jamaica (UTC-5, no DST); see the header.
void _markTimeZone() {
  final now = DateTime.now();
  mark('STATE tz offset=${now.timeZoneOffset} name=${now.timeZoneName}');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    GoogleFonts.config.allowRuntimeFetching = false;
    _markTimeZone();
    backend = CnBackend();
    _edge = _Edge(backend);
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _edge,
      realtimeClientOptions:
          RealtimeClientOptions(transport: backend.realtime.connect),
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
        autoRefreshToken: false,
      ),
      debug: false,
    );
  });

  setUp(() async {
    // M34 · EC · CN-3 F1: 20 minutes, not 3 -- the imperial journey alone
    // runs several minutes, and every "today" in a test must be one date.
    await awayFromLocalMidnight(margin: const Duration(minutes: 20));
    backend.reset();
    _edge.lenient.clear();
    _edge.rpcs.clear();
    _declaredLenient = const {};
    _declaredRpcs = const {};
    backend
      ..seedProfile(coachA, first: 'Avery', last: 'Stone', role: 'coach')
      ..seedProfile(clientC, first: 'Cara', last: 'Lane', role: 'client')
      ..seedProfile(clientD,
          first: 'Dev', last: 'Moss', role: 'client', unitPreference: 'metric');
  });

  tearDown(() async {
    for (final d in _devices) {
      d.dispose();
    }
    _devices.clear();
    try {
      await Supabase.instance.client.removeAllChannels();
    } catch (e) {
      mark('STATE removeAllChannels failed: $e');
    }
    mark('STATE cn1 unsupported: ${backend.unsupported}');
    mark('STATE cn1 refused side effects: ${backend.refused}');
    _expectLenientDeclared();
    _expectRpcsDeclared();
    expect(backend.unsupported, isEmpty,
        reason: 'CN-1 was asked something it does not emulate (a modelled '
            'table with an unmodelled filter or embed)');
  });

  testWidgets(
      'J7 → J8 (imperial member): Begin, log 135 lb, leave, resume, finish, '
      'history, coach sees it', (t) async {
    // Lenient (unmodelled) tables, all as ClientC; re-audited against the
    // lib code this test mounts (initState and post-frame loads included):
    //  * GET ai_insights — the Zone's build watches coachAdjustmentProvider
    //    (active_workout_screen.dart:1577 → workout_provider.dart:21-26 →
    //    ai_coach_service.dart:234). Its answer only draws a banner.
    //  * GET custom_exercises — ActiveWorkoutScreen.initState always calls
    //    _loadExerciseMeta (active_workout_screen.dart:308, :315-327), which
    //    reads the library once per exercise name (custom_exercise_service
    //    .dart:121-127; by id at :101-107 when the id is a library uuid).
    //    BEST-EFFORT ENRICHMENT: an empty answer keeps the safe default (RPE
    //    and PR shown, :141) and nothing asserted here depends on it.
    //  * POST workout_logs — the finish files one row
    //    (active_workout_screen.dart:1158 → workout_service.dart:72); the
    //    premise check below counts it.
    // Everything else these screens and providers read is modelled by CN-1
    // (workout_sessions, workout_set_logs, workout_program_assignments,
    // program_workouts, user_profiles, notifications, coach_client_
    // relationships) or refused as a side effect (daily_scores,
    // score_service.dart:131).
    _declaredLenient = {
      'GET ai_insights:$clientC',
      'GET custom_exercises:$clientC',
      'POST workout_logs:$clientC',
    };
    // RPCs, all as ClientC (ScoreEngine awards whoever is signed in,
    // score_engine.dart:50-88); CoachA's setup and dashboard read make none
    // (coach_program_service.dart:249-388, coach_dashboard_screen.dart:408):
    //  * award_points — a new session's start (active_workout_screen.dart:452
    //    → score_engine.dart:95, :56) and the finish (:1217 → :98).
    //  * penalize_points — reachable: Log set starts the squat's 90 s rest
    //    (active_workout_screen.dart:2185-2192), and this journey runs well
    //    over 90 s before Finish dismisses it (:1133); an overrun charges
    //    at once and per interval (:1506-1511, :1522-1528 →
    //    score_engine.dart:91, :77).
    _declaredRpcs = {
      'RPC award_points:$clientC',
      'RPC penalize_points:$clientC',
    };
    final sem = t.ensureSemantics();
    try {
      await _imperialJourney(t);
    } finally {
      sem.dispose();
    }
  });

  testWidgets('J7 (metric member): the same prescription is logged and read '
      'in kg', (t) async {
    // As the imperial test, as ClientD: the Zone's AI brief read
    // (active_workout_screen.dart:1577 → ai_coach_service.dart:234) and its
    // exercise-library read from initState (:308 → custom_exercise_service
    // .dart:121-127; BEST-EFFORT ENRICHMENT: an empty answer keeps the safe
    // default, RPE and PR shown, and nothing asserted depends on it). This
    // test never finishes, so no workout_logs write is declared.
    _declaredLenient = {
      'GET ai_insights:$clientD',
      'GET custom_exercises:$clientD',
    };
    // RPCs, as ClientD: award_points for the new session's start
    // (active_workout_screen.dart:452 → score_engine.dart:95). No finish, so
    // no workout_complete award. penalize_points: reachable only if 90 s
    // pass between Log set (rest start, :2185-2192) and the unmount (a slow
    // device; the waits allow it), via :1506-1511 / :1522-1528.
    _declaredRpcs = {
      'RPC award_points:$clientD',
      'RPC penalize_points:$clientD',
    };
    final sem = t.ensureSemantics();
    try {
      await _metricJourney(t);
    } finally {
      sem.dispose();
    }
  });
}

Future<void> _imperialJourney(WidgetTester t) async {
    final overflows = watchOverflows('beta_j07_j08');
    // QA F2: the J8 history date check is a local-date check, so the device
    // must be west of UTC. Fail first, with the zone to set, not late.
    final offset = DateTime.now().timeZoneOffset;
    expect(offset.isNegative, isTrue,
        reason: 'J8 needs a device west of UTC: set the AVD time zone to '
            'America/Jamaica (UTC-5) before the run; this device is at '
            'UTC offset $offset');
    final coach = _device(coachA);
    final client = _device(clientC);
    _seedActiveCoach(coachA, clientC);
    await _buildAndAssign(coach, clientC);

    // CoachA's dashboard is open on this week's workouts: none yet.
    coach.open(clientWorkoutLogsProvider);
    expect(await coach.read(clientWorkoutLogsProvider.future), isEmpty);

    // ── J7 · ClientC opens the app on Home ────────────────────────────────
    await backend.turn(client);
    final router = await _mountClient(t, client);
    await _until(t, 'Home has read the plan', () => shown('Lower body A'));
    // J7: "the resume banner appears only for a session left in progress" —
    // none yet.
    expect(find.text('Resume Workout?'), findsNothing,
        reason: 'no resume banner before any session exists');
    await ready(t, 'j07_home_today', hold: const Duration(seconds: 6));

    // J7 · Begin session → the Zone.
    await _beginFromHome(t);
    expect(backend.rows('workout_sessions').single['status'], 'in_progress');
    await ready(t, 'j07_zone_open', hold: const Duration(seconds: 6));

    // J7 · log set 1 of Back Squat at the prescribed load.
    await _logFirstSet(t);
    final log = backend.rows('workout_set_logs').single;
    expect(log['user_id'], clientC);
    expect((log['weight_kg'] as num).toDouble(), closeTo(_kgFor135lb, 1e-6),
        reason: 'stored in kg');
    // J7 PASS: "loads read in the member's unit (e.g. 135 lb, never
    // 61.23496995kg)" — the logged row, as the Zone draws it.
    await _until(t, 'the logged row reads 135 lb',
        () => _inRow(0, find.text('135')).evaluate().isNotEmpty);
    expect(_inRow(0, find.text('lb')), findsWidgets);
    expect(find.textContaining('61.2'), findsNothing,
        reason: 'no stray kg figure anywhere on the Zone');
    expect(find.textContaining('61.23496995'), findsNothing);
    mark('STATE j07 row0 shows 135 lb');
    await ready(t, 'j07_set_logged_lb', hold: const Duration(seconds: 6));

    // J7 · leave for now → Home: the banner offers the session left open.
    await _tap(t, find.byIcon(Icons.close).first);
    await _until(t, 'the leave dialog',
        () => _inDialog(find.text('Leave For Now')).evaluate().isNotEmpty);
    await _tap(t, _inDialog(find.text('Leave For Now')));
    await _until(t, 'the resume banner on Home',
        () => shown('Resume Workout?'));
    expect(backend.rows('workout_sessions').single['status'], 'in_progress',
        reason: 'Leave For Now keeps the session open');
    expect(find.textContaining('Lower body A •'), findsOneWidget,
        reason: 'the banner names the session left open');
    await ready(t, 'j07_resume_banner', hold: const Duration(seconds: 6));

    // J7 · Resume → the same session, set 1 still logged in lb.
    await _tap(t, find.text('Resume'));
    await _warmUpIfAsked(t);
    await _until(t, 'back in the Zone with 1 of $_totalSets done',
        () => find.textContaining('Finish Early (1/$_totalSets sets)')
            .evaluate()
            .isNotEmpty);
    expect(backend.rows('workout_sessions'), hasLength(1),
        reason: 'resumed, not a second session');
    await _until(t, 'the restored row reads 135 lb',
        () => _inRow(0, find.text('135')).evaluate().isNotEmpty);
    expect(find.textContaining('61.2'), findsNothing);

    // ── J8 · finish ───────────────────────────────────────────────────────
    await _tap(t, find.textContaining('Finish Early (1/$_totalSets sets)'));
    await _until(t, 'the summary',
        () => find.byType(WorkoutCompleteDialog).evaluate().isNotEmpty,
        seconds: 60);
    // J8 PASS "summary" — raised only once the server holds the session as
    // completed (the workout_logs write is answered by [_Edge]: NOT
    // HERMETIC, see the header).
    final done = backend.rows('workout_sessions').single;
    expect(done['status'], 'completed');
    expect(done['completed_at'], endsWith('Z'));
    expect(
        t.widget<WorkoutCompleteDialog>(find.byType(WorkoutCompleteDialog))
            .setsLogged,
        1,
        reason: 'the summary counts the one confirmed set');
    expect(_edge.lenient.where((l) => l.startsWith('POST workout_logs:')),
        hasLength(1),
        reason: 'premise: the finish filed one workout_logs row');
    mark('STATE j08 summary sets=1 session=completed');
    await ready(t, 'j08_summary', hold: const Duration(seconds: 6));

    // Skip the rating: back to Home, nothing left to resume or begin.
    await _tap(t, find.descendant(
        of: find.byType(WorkoutCompleteDialog), matching: find.text('Skip')));
    await _until(t, 'Home after the finish',
        () => shown('No session assigned for today'));
    expect(find.text('Resume Workout?'), findsNothing,
        reason: 'J7: no banner once the session is finished');
    expect(find.text(HomeSession.beginLabel), findsNothing);
    await ready(t, 'j08_home_after', hold: const Duration(seconds: 6));

    // J8 PASS "history shows it under today's local date".
    router.go('/workout-history');
    final now = DateTime.now();
    final today = _localDay(now);
    final todayUtc = _localDay(now.toUtc());
    // The session was completed now: its UTC date differs from the local one
    // only late in the local evening (from 19:00 in America/Jamaica). Then a
    // screen dating by UTC would show `todayUtc`, and that is refused below.
    // Otherwise this step proves "shown under today" only; the local-vs-UTC
    // proof at any hour is J11's (beta_j11_progress_device_test.dart, seeded).
    final discriminates = today != todayUtc;
    mark('STATE j08 history date discriminates=$discriminates '
        'local="$today" utc="$todayUtc"');
    await _until(t, 'history lists the session',
        () => shown('Lower body A') &&
            find.textContaining(today).evaluate().isNotEmpty);
    if (discriminates) {
      expect(find.textContaining(todayUtc), findsNothing,
          reason: 'J8: dated by the local day, not the UTC one');
    }
    await _tap(t, find.text('Lower body A'));
    await _until(t, 'the session\'s set in lb', () => shown('135 lb'));
    expect(find.textContaining('61.2'), findsNothing);
    mark('STATE j08 history today="$today" set="135 lb"');
    await ready(t, 'j08_history_today', hold: const Duration(seconds: 6));
    await _unmount(t);

    // ── J8 · CoachA's open dashboard, without reopening ───────────────────
    await backend.signIn(coachA);
    expect(await coach.read(clientWorkoutLogsProvider.future), isEmpty,
        reason: 'premise: held until realtime delivers');
    final told = await backend.turn(coach);
    mark('STATE j08 coach told: ${[for (final n in told) n['type']]}');
    final logs = await coach.read(clientWorkoutLogsProvider.future);
    expect(logs, hasLength(1),
        reason: 'J8: the dashboard shows the completion without reopening '
            '(#163, the workout_sessions tick)');
    expect(logs.single['user_id'], clientC);

    mark('STATE beta_j07_j08 overflows=${overflows.length}');
}

Future<void> _metricJourney(WidgetTester t) async {
    final coach = _device(coachA);
    final client = _device(clientD);
    _seedActiveCoach(coachA, clientD);
    await _buildAndAssign(coach, clientD);

    await backend.turn(client);
    await _mountClient(t, client);
    await _beginFromHome(t);
    await _logFirstSet(t);
    expect(
        (backend.rows('workout_set_logs').single['weight_kg'] as num)
            .toDouble(),
        closeTo(_kgFor135lb, 1e-6));
    // J7 PASS "kg if the profile is metric": rounded, never the raw kg.
    await _until(t, 'the logged row reads 61.2 kg',
        () => _inRow(0, find.text('61.2')).evaluate().isNotEmpty);
    expect(_inRow(0, find.text('kg')), findsWidgets);
    expect(find.textContaining('61.23496995'), findsNothing);
    expect(_inRow(0, find.text('135')), findsNothing);
    mark('STATE j07 metric row0 shows 61.2 kg');
    await ready(t, 'j07_set_logged_kg', hold: const Duration(seconds: 6));
    await _unmount(t);
}
