// No backend. M32 CN-3 · walkthrough journey 11 (client progress visibility),
// driven on the device through the real screens.
//
// NO BACKEND, NO NETWORK, NO CREDENTIALS. Supabase points at an unroutable
// address (http://127.0.0.1:1) and every request is answered in memory by the
// CN-1 two-actor fake (test/journeys/m32_cn1_backend.dart, imported as is:
// QA's read rules through 192 — a coach reads an ACTIVE client's sessions and
// sets, nobody else's). Tables CN-1 does not model are answered EMPTY by
// [_Edge] and printed as `M19DEV STATE lenient …`; nothing asserted below
// depends on one. FAIL-CLOSED: both tests declare NO lenient request
// ([_declaredLenient] empty) and NO RPC ([_declaredRpcs] empty), so teardown
// fails on any request to an unmodelled table and on any RPC (CN-1 answers
// RPCs `null` for anyone, so they are pinned too). Requests to tables CN-1
// models are judged by CN-1's emulated rules, not pinned per request; Edge
// Functions, storage and any other path are refused by CN-1 and fail
// teardown through `unsupported`. Google Fonts runtime fetching is off (no
// font download).
// Dev defines only: run with `--dart-define-from-file=dart_defines/dev.json`.
//
// TIME ZONE: the run MUST use America/Jamaica (UTC-5, no DST); set the AVD's
// time zone before the run. The imperial test fails at its start, naming the
// zone, on a device at UTC (offset 0); the device's offset is printed as
// `M19DEV STATE tz offset=…`. The seed is placed relative to the device's own
// offset, so the local-vs-UTC date checks discriminate on any non-zero
// offset (in Jamaica: yesterday 21:30 local, 02:30 UTC today).
//
//   flutter test integration_test/beta_j11_progress_device_test.dart \
//     -d emulator-5554 --dart-define-from-file=dart_defines/dev.json
//
// STATUS: AUTHORED, UNRUN ON A DEVICE (M32 CN-3). Running it is a separate,
// owner-authorized NEEDS-DEVICE step.
//
// Source: docs/WEEK1_ACCEPTANCE_WALKTHROUGH.md §11 (lines 127-130).
//
// The history is SEEDED as the server holds it after two finished workouts
// (yesterday evening, local, and today), because J7–J8 (the other driver)
// already walk a finish through the screens, and `logged_at` is a database
// default (now()): since M33 PK-8 this fake fills it with now() on app writes
// as QA does, so sets the app logged during this run would all be dated
// today -- yesterday's can only be seeded. Yesterday's time is chosen
// from the device's offset so that its UTC date is another day (west of UTC
// the next day, east of it the day before): a screen that dated by UTC would
// show the wrong day.
//
// COVERED HERE (hermetic, real screens):
//   J11 "ClientC → Workout history: latest first, local dates, member's
//       units": the real WorkoutHistoryScreen — today's session above
//       yesterday's, each under its LOCAL date, a set in lb ("135 lb").
//   J11 "ClientC → Strength progression: latest first, local dates, member's
//       units": the real StrengthProgressionScreen — Current PR "145 lb",
//       session rows newest first under local yyyy-mm-dd dates, chart label
//       "MAX WEIGHT (lb)"; an UNCONFIRMED 200 lb set is not counted; a metric
//       member reads the same data in kg ("65.8 kg").
//   J11 "CoachA sees ClientC's progress": the coach's per-client providers
//       the client page reads (`clientRecentSessionsProvider`,
//       `clientPersonalRecordsProvider`): CoachA gets both sessions (latest
//       first) and the 145 lb record.
//
// COVERED AGAINST THE FAKE ONLY (fake-rule level, CN-1 emulated RLS; QA RLS
// is proven only by the live walkthrough or the live suite):
//   J11 "CoachB does not see ClientC's progress": through the same two
//       providers CoachB gets nothing under CN-1's hand-written read rule
//       (m32_cn1_backend.dart canSee). The providers add no coach filter of
//       their own, so the empty result is the emulated rule's, not QA's;
//       only a coach never linked to ClientC is tried (an ended or pending
//       coach, the G-1 class, is left for the live suite).
//
// NOT HERMETIC (left for the live QA walkthrough, and why):
//   * J11 "ClientC → Progress" (the Progress tab: body weight, photos,
//     measurements): those tables are not modelled by CN-1 (answered empty).
//   * J11 "CoachA → client detail" as drawn: the client page reads tables the
//     fake does not model (photos, weights, habits, daily_scores); only the
//     two progress providers are asserted, not the page.
//   * Server-side PR detection (detect_pr_on_set_log) is not emulated.

import 'dart:convert';

import 'package:circle_fitness/core/theme/twelve_circle_theme.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart'
    show clientPersonalRecordsProvider, clientRecentSessionsProvider;
import 'package:circle_fitness/features/workout/presentation/strength_progression_screen.dart';
import 'package:circle_fitness/features/workout/presentation/workout_history_screen.dart';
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

// ── The no-backend edge (same as beta_j07_j08_workout_device_test.dart) ─────

/// Forwards every request CN-1 models to it, unchanged. A table CN-1 does
/// not model (and does not deliberately refuse) is answered empty instead of
/// 501, and recorded in [lenient] and printed.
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

const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
];
const _kgFor135lb = 61.23496995;
const _kgFor145lb = 65.77089365;
const _kgFor200lb = 90.718474;

Device _device(String uid) {
  final d = Device(backend, uid);
  _devices.add(d);
  return d;
}

String _historyDay(DateTime local) =>
    '${_months[local.month - 1]} ${local.day}, ${local.year}';

String _ymd(DateTime local) => '${local.year}-'
    '${local.month.toString().padLeft(2, '0')}-'
    '${local.day.toString().padLeft(2, '0')}';

/// A local time YESTERDAY whose UTC calendar date is not yesterday, for the
/// device's own offset (QA F2): the midpoint of the hours where the two dates
/// differ. West of UTC (offset o < 0) that is the evening, from 24 h + o to
/// midnight (America/Jamaica, UTC-5: 21:30, UTC the next day); east of UTC it
/// is the early morning, from midnight to o (UTC+2: 01:00, UTC the day
/// before). At UTC no such time exists; [_imperial] refuses that device
/// first. Yesterday's own offset is used, so a DST change overnight is
/// followed.
DateTime _yesterdayOffUtcDate(DateTime now) {
  final noon = DateTime(now.year, now.month, now.day - 1, 12);
  final o = noon.timeZoneOffset.inMinutes;
  final minute = o < 0 ? 24 * 60 + o ~/ 2 : o ~/ 2;
  return DateTime(noon.year, noon.month, noon.day, 0, minute);
}

/// Seeded history for [client] under an active [coach] (see the header):
/// yesterday "Lower body A" at a local time whose UTC date is another day
/// ([_yesterdayOffUtcDate]; Back Squat 2 × 8 at 135 lb), and now
/// "Lower body B" (Back Squat 1 × 5 at 145 lb, plus a 200 lb set typed in and
/// never confirmed). Returns (yesterday, today) as local times.
(DateTime, DateTime) _seedHistory(String coach, String client) {
  backend.serverInsert('coach_client_relationships', {
    'coach_id': coach,
    'client_id': client,
    'status': 'active',
    'initiated_by': 'client',
    'activated_at': backend.now(),
  });
  final now = DateTime.now();
  final yesterday = _yesterdayOffUtcDate(now);
  final today = now;
  void session(String id, String title, DateTime local) =>
      backend.serverInsert('workout_sessions', {
        'id': id,
        'user_id': client,
        'workout_id': 'w-$id',
        'workout_title': title,
        'status': 'completed',
        'started_at': local
            .subtract(const Duration(minutes: 45))
            .toUtc()
            .toIso8601String(),
        'completed_at': local.toUtc().toIso8601String(),
        'duration_seconds': 2700,
        'calories_burned': 0,
      });
  void set(String sessionId, int n, double kg, int reps, DateTime local,
          {bool completed = true}) =>
      backend.serverInsert('workout_set_logs', {
        'user_id': client,
        'session_id': sessionId,
        'exercise_name': 'Back Squat',
        'set_id': '$sessionId-set-$n',
        'set_number': n,
        'weight_kg': kg,
        'reps': reps,
        'completed': completed,
        'logged_at': local.toUtc().toIso8601String(),
      });
  session('s-yesterday', 'Lower body A', yesterday);
  set('s-yesterday', 1, _kgFor135lb, 8, yesterday);
  set('s-yesterday', 2, _kgFor135lb, 8, yesterday);
  session('s-today', 'Lower body B', today);
  set('s-today', 1, _kgFor145lb, 5, today);
  set('s-today', 2, _kgFor200lb, 5, today, completed: false);
  return (yesterday, today);
}

// ── Apps ─────────────────────────────────────────────────────────────────────

Future<GoRouter> _mountClient(WidgetTester t, Device client) async {
  final router = GoRouter(initialLocation: '/workout-history', routes: [
    ShellRoute(builder: (_, __, child) => Scaffold(body: child), routes: [
      GoRoute(
          path: '/workout-history',
          builder: (_, __) => const WorkoutHistoryScreen()),
      GoRoute(
          path: '/strength-progression',
          builder: (_, __) => const StrengthProgressionScreen()),
      GoRoute(path: '/train', builder: (_, __) => const Text('train (stand-in)')),
      GoRoute(path: '/home', builder: (_, __) => const Text('home (stand-in)')),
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

double _y(WidgetTester t, Finder f) => t.getTopLeft(f.first).dy;

/// The lenient requests (`METHOD table:actor`, as [_Edge] records them) this
/// test is DECLARED to make. Set at the start of each test; teardown fails on
/// any lenient read or write outside it (another table, another method or
/// another actor), so a load-bearing read moved to an unmodelled table, or an
/// unexpected write, cannot pass silently (QA F3 / security #2: fail-closed).
Set<String> _declaredLenient = const {};

/// The RPCs (`RPC name:actor`) this test is DECLARED to make, pinned as the
/// lenient tables are (security CN-3 r2 #1). CN-1 answers every RPC but
/// `client_plan` with 200 `null` for any actor, so without this pin an RPC
/// made as the wrong account, or a new one, would pass. Teardown fails on
/// any RPC outside the set (another name or another actor).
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

/// The device's zone, as a STATE line (QA F2); see the header.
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
    // M34 · EC · CN-3 F1: 20 minutes, as the other drivers (a journey can
    // run several minutes).
    await awayFromLocalMidnight(margin: const Duration(minutes: 20));
    backend.reset();
    _edge.lenient.clear();
    _edge.rpcs.clear();
    _declaredLenient = const {};
    _declaredRpcs = const {};
    backend
      ..seedProfile(coachA, first: 'Avery', last: 'Stone', role: 'coach')
      ..seedProfile(coachB, first: 'Blake', last: 'Reyes', role: 'coach')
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
    // As j07 and j09 (security CN-3 r2 note 3): logged, not asserted; a
    // refusal is answered 403, which fails closed.
    mark('STATE cn1 refused side effects: ${backend.refused}');
    _expectLenientDeclared();
    _expectRpcsDeclared();
    expect(backend.unsupported, isEmpty,
        reason: 'CN-1 was asked something it does not emulate (a modelled '
            'table with an unmodelled filter or embed)');
  });

  testWidgets(
      'J11 imperial member: history and strength latest first, local dates, '
      'lb; CoachA sees it; CoachB sees nothing (fake-rule level, CN-1 '
      'emulated RLS; QA RLS is proven only by the live walkthrough or the '
      'live suite)', (t) async {
    // Re-audited against the lib code this test mounts (initState and
    // post-frame loads included). Every read is to a modelled table, so no
    // lenient request is declared and any one fails teardown:
    //  * WorkoutHistoryScreen: workoutHistoryProvider (workout_provider.dart
    //    :406-409 → workout_service.dart:295, workout_sessions) and the
    //    expanded session's sets (workout_history_screen.dart:25-28 →
    //    workout_service.dart:316, workout_set_logs); its AppScaffold header
    //    reads the profile and the unread count (user_profiles,
    //    auth_provider.dart:91; notifications, app_top_nav.dart:58).
    //  * StrengthProgressionScreen: loggedExerciseNamesProvider and
    //    exerciseProgressionProvider (strength_progression_screen.dart:35,
    //    :128 → workout_service.dart:451, :380, workout_set_logs);
    //    memberPrefersMetricProvider (:129 → load_format.dart:25,
    //    user_profiles).
    //  * The coach providers (workout_provider.dart:1019-1029 →
    //    workout_service.dart:617, :633: workout_set_logs, workout_sessions).
    // No RPC: none of these screens, providers or services calls one.
    _declaredLenient = const {};
    _declaredRpcs = const {};
    await _imperial(t);
  });

  testWidgets('J11 metric member: strength progression in kg', (t) async {
    // The strength screen only (see the imperial test's audit): no lenient
    // request and no RPC.
    _declaredLenient = const {};
    _declaredRpcs = const {};
    await _metric(t);
  });
}

Future<void> _imperial(WidgetTester t) async {
  final overflows = watchOverflows('beta_j11');
  // QA F2: the local-date checks below need a device off UTC. Fail first,
  // naming the zone the run must use.
  final offset = DateTime.now().timeZoneOffset;
  expect(offset, isNot(Duration.zero),
      reason: 'J11 local-date checks need a device off UTC: set the AVD time '
          'zone to America/Jamaica (UTC-5) before the run; this device is at '
          'UTC offset $offset');
  final (yesterday, today) = _seedHistory(coachA, clientC);
  final yUtc = yesterday.toUtc();
  mark('STATE j11 seed yesterday_local=$yesterday yesterday_utc='
      '${yUtc.toIso8601String()} offset=$offset');
  expect(_ymd(yesterday), isNot(_ymd(yUtc)),
      reason: "premise: yesterday's seed has a UTC date other than its local "
          'one, so a screen dating by UTC would show the wrong day');
  final coach = _device(coachA);
  final other = _device(coachB);
  final client = _device(clientC);

  // ── ClientC · Workout history ─────────────────────────────────────────────
  await backend.turn(client);
  final router = await _mountClient(t, client);
  await _until(t, 'history lists both sessions',
      () => shown('Lower body A') && shown('Lower body B'));
  // Latest first.
  expect(_y(t, find.text('Lower body B')),
      lessThan(_y(t, find.text('Lower body A'))),
      reason: "J11: latest first — today's session above yesterday's");
  // Local dates. West of UTC yesterday's UTC date is today (a UTC-dating
  // screen shows today twice); east of it, the day before (a UTC-dating
  // screen shows that day and not yesterday).
  expect(find.textContaining(_historyDay(today)), findsOneWidget);
  expect(find.textContaining(_historyDay(yesterday)), findsOneWidget,
      reason: 'J11: dated by the local day it was done, not the UTC one');
  if (_historyDay(yUtc) != _historyDay(today)) {
    expect(find.textContaining(_historyDay(yUtc)), findsNothing,
        reason: "J11: yesterday's UTC date is not shown");
  }
  mark('STATE j11 history dates today="${_historyDay(today)}" '
      'yesterday="${_historyDay(yesterday)}" '
      'yesterday_utc="${yesterday.toUtc().toIso8601String()}"');
  await ready(t, 'j11_history', hold: const Duration(seconds: 6));
  // Member's units: yesterday's sets, expanded.
  await _tap(t, find.text('Lower body A'));
  await _until(t, "yesterday's sets in lb", () => shown('135 lb'));
  expect(find.textContaining('61.2'), findsNothing);
  await ready(t, 'j11_history_sets_lb', hold: const Duration(seconds: 6));

  // ── ClientC · Strength progression ────────────────────────────────────────
  router.go('/strength-progression');
  await _until(t, 'the progression for Back Squat',
      () => shown('Current PR') && find.textContaining('MAX WEIGHT').evaluate().isNotEmpty);
  expect(find.text('MAX WEIGHT (lb)'), findsOneWidget,
      reason: "J11: the chart names the member's unit");
  await _until(t, 'Current PR 145 lb', () => shown('145 lb'));
  expect(find.text('200 lb'), findsNothing,
      reason: 'an unconfirmed set is not a record');
  expect(find.textContaining('65.8'), findsNothing);
  // Session rows: newest first, local dates.
  final todayRow = find.text(_ymd(today));
  final yesterdayRow = find.text(_ymd(yesterday));
  await t.ensureVisible(yesterdayRow.first);
  await t.pump(const Duration(milliseconds: 300));
  expect(todayRow, findsWidgets);
  expect(yesterdayRow, findsWidgets);
  expect(_y(t, todayRow), lessThan(_y(t, yesterdayRow)),
      reason: 'J11: latest first in the session history');
  expect(find.text('135 lb'), findsWidgets);
  mark('STATE j11 strength PR=145 lb rows ${_ymd(today)} > ${_ymd(yesterday)}');
  await ready(t, 'j11_strength_lb', hold: const Duration(seconds: 6));
  await _unmount(t);

  // ── CoachA sees ClientC's progress; CoachB does not ───────────────────────
  await backend.turn(coach);
  coach
    ..open(clientRecentSessionsProvider(clientC))
    ..open(clientPersonalRecordsProvider(clientC));
  final sessions = await coach.read(clientRecentSessionsProvider(clientC).future);
  expect([for (final s in sessions) s['workout_title']],
      ['Lower body B', 'Lower body A'],
      reason: 'J11: CoachA sees both, latest first');
  final records =
      await coach.read(clientPersonalRecordsProvider(clientC).future);
  final squat = records.firstWhere((r) => r['exercise_name'] == 'Back Squat');
  expect((squat['weight_kg'] as num).toDouble(), closeTo(_kgFor145lb, 1e-6),
      reason: 'the confirmed best, not the unconfirmed 200 lb');

  // CoachB: FAKE-RULE LEVEL ONLY (CN-1 emulated RLS, m32_cn1_backend.dart
  // canSee; QA RLS is proven only by the live walkthrough or the live
  // suite). Only a coach never linked to ClientC is tried.
  await backend.turn(other);
  other
    ..open(clientRecentSessionsProvider(clientC))
    ..open(clientPersonalRecordsProvider(clientC));
  expect(await other.read(clientRecentSessionsProvider(clientC).future), isEmpty,
      reason: "J11 (fake-rule level): CoachB gets none of ClientC's sessions "
          'under the emulated rule');
  expect(await other.read(clientPersonalRecordsProvider(clientC).future),
      isEmpty,
      reason: "J11 (fake-rule level): CoachB gets none of ClientC's records "
          'under the emulated rule');
  mark('STATE j11 coachA sessions=${sessions.length} '
      'coachB sessions=0 (fake-rule level)');
  mark('STATE beta_j11 overflows=${overflows.length}');
}

Future<void> _metric(WidgetTester t) async {
  final (_, today) = _seedHistory(coachA, clientD);
  final client = _device(clientD);
  await backend.turn(client);
  final router = await _mountClient(t, client);
  router.go('/strength-progression');
  await _until(t, 'the progression in kg',
      () => find.text('MAX WEIGHT (kg)').evaluate().isNotEmpty,
      seconds: 60);
  await _until(t, 'Current PR 65.8 kg', () => shown('65.8 kg'));
  expect(find.text('145 lb'), findsNothing);
  expect(find.text('61.2 kg'), findsWidgets,
      reason: "yesterday's 135 lb sets, in kg");
  expect(find.text(_ymd(today)), findsWidgets);
  mark('STATE j11 metric PR=65.8 kg');
  await ready(t, 'j11_strength_kg', hold: const Duration(seconds: 6));
  await _unmount(t);
}
