// No backend. M32 CN-3 · walkthrough journeys 9 (check-in submission) and 10
// (coach check-in review), driven on the device through the real screens.
//
// NO BACKEND, NO NETWORK, NO CREDENTIALS. Supabase points at an unroutable
// address (http://127.0.0.1:1) and every request is answered in memory by the
// CN-1 two-actor fake (test/journeys/m32_cn1_backend.dart, imported as is: QA's
// rules through 192, including trg_notify_coach_on_checkin and
// trg_checkin_authorship). Tables CN-1 does not model are answered EMPTY by
// [_Edge] and printed as `M19DEV STATE lenient …`; nothing asserted below
// depends on one. FAIL-CLOSED: the test declares the exact lenient requests
// it may make ([_declaredLenient]: `GET coaching_calls` as ClientC, no
// write) and the exact RPCs ([_declaredRpcs]: `award_points` as ClientC);
// teardown fails on a lenient request to any other table, method or actor,
// and on an RPC of any other name or actor, including one attempted while
// "offline" (CN-1 answers RPCs `null` for anyone, so they are pinned too).
// Requests to tables CN-1 models are judged by CN-1's emulated rules, not
// pinned per request; Edge Functions, storage and any other path are
// refused by CN-1 and fail teardown through `unsupported`. Google Fonts
// runtime fetching is off (no font download).
// Dev defines only: run with `--dart-define-from-file=dart_defines/dev.json`.
//
// TIME ZONE: the run must use America/Jamaica (UTC-5, no DST), as the other
// CN-3 drivers; set the AVD's time zone before the run. Nothing here asserts
// a local-vs-UTC date, so no offset is required, but the device's offset is
// printed as `M19DEV STATE tz offset=…`.
//
//   flutter test integration_test/beta_j09_j10_checkin_device_test.dart \
//     -d emulator-5554 --dart-define-from-file=dart_defines/dev.json
//
// STATUS: AUTHORED, UNRUN ON A DEVICE (M32 CN-3). Running it is a separate,
// owner-authorized NEEDS-DEVICE step.
//
// Source: docs/WEEK1_ACCEPTANCE_WALKTHROUGH.md §9 (lines 111-115) and §10
// (lines 117-125). Each step below names the PASS item it covers.
//
// COVERED HERE (hermetic, real screens):
//   J9 "/checkins → fill the weekly check-in → submit": the real check-in hub
//      (CheckinScreen) → "Start check-in" → the real form
//      (DailyCheckinScreen): mood, energy, notes, submit.
//   J9 "offline → a failure message, the form keeps its values": every write
//      fails to connect; the form says "Failed to save. Please try again.",
//      nothing is stored, and the notes, mood and energy are still there.
//      (CN-1 could not cover this: its form was not mounted.)
//   J9 "'submitted' only when saved": the success dialog appears only after
//      the row is on the (fake) server, with the coach named.
//   J9 "CoachA's queue and open dashboard show it": the coach's queue and
//      dashboard PROVIDERS, held open on the coach's own container, re-read on
//      delivery (the trigger's notification + the weekly_checkins tick).
//   J10 "/coach-checkin-review → open ClientC's check-in → feedback → submit":
//      the real review screen opens the client's week; a reply sent while the
//      connection is down says "Failed to submit feedback. Try again." and
//      writes nothing; sent again, "Feedback submitted!" only after the row is
//      `reviewed` on the server.
//   J10 "ClientC gets 'Coach Feedback Ready' and sees the feedback on the
//      check-in": the notification row, then the real hub row ("… replied")
//      and the real check-in detail showing the reply.
//
// COVERED AGAINST THE FAKE ONLY (fake-rule level, CN-1 emulated RLS; QA RLS
// is proven only by the live walkthrough or the live suite):
//   J10 "CoachB cannot review ClientC's check-in": with CN-1's hand-written
//      rules, CoachB's real review screen opens on an empty queue ("No
//      check-in selected"), and CoachB's direct attempt (the service call the
//      screen makes) reaches the fake as CoachB's PATCH, is refused and is
//      reported as a failure; the row is unchanged and the client is told
//      nothing. This shows the app's handling under the emulated rule, not
//      that QA's weekly_checkins UPDATE policy refuses CoachB. Only a coach
//      never linked to ClientC is tried; an ended or pending coach (the G-1
//      class) is left for the live suite. `false` is also what the service
//      returns on a thrown error, so a 0-row answer is not distinguished
//      from a refusal here.
//
// NOT HERMETIC (left for the live QA walkthrough, and why):
//   * "within seconds" / "live" on a second phone: here each actor's app is
//     unmounted before the other acts (one session at a time), so the coach's
//     queue SCREEN and the client's hub SCREEN are opened after delivery. The
//     live re-read is asserted on the providers only (as CN-1 does); a real
//     two-phone run needs two accounts and realtime.
//   * Real offline (airplane mode): simulated as connection failures on writes.
//   * The points that follow a check-in (daily_scores, refused by CN-1;
//     OD-22 undecided).
//   * J10 "Open decision: resubmitting after a review (DEC 6)": record-only in
//     the walkthrough; not asserted here (CN-1 records today's behaviour).

import 'dart:convert';
import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/theme/twelve_circle_theme.dart';
import 'package:circle_fitness/features/checkins/data/weekly_checkin_service.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart'
    show coachSubmittedCheckinsProvider;
import 'package:circle_fitness/features/checkins/presentation/checkin_detail_screen.dart';
import 'package:circle_fitness/features/checkins/presentation/checkin_screen.dart';
import 'package:circle_fitness/features/checkins/presentation/coach_checkin_review_screen.dart';
import 'package:circle_fitness/features/checkins/presentation/daily_checkin_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show clientCheckinsProvider;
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

const _notes = 'Tough week, slept badly';
const _reply = 'Sleep first this week. Lights out by 10:30.';
const _coachDashboardStandIn = 'coach dashboard (stand-in)';
const _homeStandIn = 'home (stand-in)';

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

// ── Apps ─────────────────────────────────────────────────────────────────────

/// The client's app: the real hub, form and detail; Home and Progress are
/// stand-ins (only their names are reached).
Future<void> _mountClient(WidgetTester t, Device client) async {
  final router = GoRouter(initialLocation: '/checkins', routes: [
    ShellRoute(builder: (_, __, child) => Scaffold(body: child), routes: [
      GoRoute(path: '/home', builder: (_, __) => const Text(_homeStandIn)),
      GoRoute(path: '/checkins', builder: (_, __) => const CheckinScreen()),
      GoRoute(
          path: '/daily-checkin',
          builder: (_, __) => const DailyCheckinScreen()),
      GoRoute(
          path: '/checkin-detail',
          builder: (_, __) => const CheckinDetailScreen()),
      GoRoute(
          path: '/progress',
          builder: (_, __) => const Text('progress (stand-in)')),
    ]),
  ]);
  addTearDown(router.dispose);
  await t.pumpWidget(UncontrolledProviderScope(
    container: client.container,
    child: MaterialApp.router(
        theme: TwelveCircleTheme.theme, routerConfig: router),
  ));
  await t.pump();
}

/// A coach's app on the real review screen; where it leaves to (the coach
/// dashboard) is a stand-in.
Future<void> _mountCoachReview(WidgetTester t, Device coach) async {
  final router =
      GoRouter(initialLocation: '/coach-checkin-review', routes: [
    ShellRoute(builder: (_, __, child) => Scaffold(body: child), routes: [
      GoRoute(
          path: '/coach-dashboard',
          builder: (_, __) => const Text(_coachDashboardStandIn)),
      GoRoute(
          path: '/coach-checkin-review',
          builder: (_, __) => const CoachCheckinReviewScreen()),
    ]),
  ]);
  addTearDown(router.dispose);
  await t.pumpWidget(UncontrolledProviderScope(
    container: coach.container,
    child: MaterialApp.router(
        theme: TwelveCircleTheme.theme, routerConfig: router),
  ));
  await t.pump();
}

Future<void> _unmount(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  await t.pump(const Duration(seconds: 1));
}

// ── Driver helpers ───────────────────────────────────────────────────────────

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

/// A finder scoped to the open dialog (see the Back to Home tap).
Finder _inDialog(Finder f) =>
    find.descendant(of: find.byType(Dialog), matching: f);

Finder _fieldWithHint(String hint) => find.byWidgetPredicate(
    (w) => w is TextField && w.decoration?.hintText == hint);

/// The form's submit: `Send to (coach)` once the coach is read, else the
/// shipped "Submit Check-In" (checkin_hub.dart:151-156).
Finder _submitButton() => find.byWidgetPredicate((w) =>
    w is Text &&
    (w.data == 'Submit Check-In' || (w.data?.startsWith('Send to ') ?? false)));

bool _selected(WidgetTester t, String label) =>
    t.getSemantics(find.bySemanticsLabel(label)).getSemanticsData()
        .flagsCollection
        .isSelected ==
    Tristate.isTrue;

/// Waits for SnackBars to clear, so the next one is the next answer.
Future<void> _snackGone(WidgetTester t) => waitFor(
    t, () => find.byType(SnackBar).evaluate().isEmpty,
    timeout: const Duration(seconds: 12));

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
    // The check-in's week is the local week of now: kept clear of midnight.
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
      ..seedProfile(clientC, first: 'Cara', last: 'Lane', role: 'client');
  });

  tearDown(() async {
    backend.offline = false;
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
      'J9 → J10: offline refused, submitted, CoachB refused (fake-rule '
      'level, CN-1 emulated RLS; QA RLS is proven only by the live '
      'walkthrough or the live suite), reviewed (offline refused first), '
      'client sees the reply', (t) async {
    // Lenient (unmodelled) tables; re-audited against the lib code this test
    // mounts (initState and post-frame loads included):
    //  * GET coaching_calls as ClientC — CheckinScreen.initState calls
    //    _loadCalls (checkin_screen.dart:136 → :196); it lists upcoming
    //    calls only, and nothing asserted depends on it. Its follow-up
    //    public_profiles read (:229, modelled) runs only for a named call.
    // Not reached, so not declared: nutrition_logs (weekly_checkin_service
    // .dart:163) is read only when a nutrition plan exists (:152-159), and
    // none is seeded. Everything else the hub, form, detail and review
    // screens and the coach providers read is modelled (weekly_checkins,
    // coach_client_relationships, public_profiles, client_nutrition_plans,
    // user_profiles, notifications) or refused as a side effect
    // (daily_scores, ScoreService.addCheckinPoints, :271). No lenient write.
    _declaredLenient = {'GET coaching_calls:$clientC'};
    // RPCs: only award_points, as ClientC, after the ONLINE submit
    // (weekly_checkin_service.dart:279 → score_engine.dart:134, :56; the
    // offline submit returns false at :260 before it). The review
    // (submitCoachFeedback, :468-505), the hub, the detail and the coach
    // providers make none; CoachA and CoachB make none.
    _declaredRpcs = {'RPC award_points:$clientC'};
    final sem = t.ensureSemantics();
    try {
      await _journey(t);
    } finally {
      sem.dispose();
    }
  });
}

Future<void> _journey(WidgetTester t) async {
  final overflows = watchOverflows('beta_j09_j10');
  _seedActiveCoach(coachA, clientC);
  final coach = _device(coachA);
  final other = _device(coachB);
  final client = _device(clientC);

  // CoachA has the review queue and the dashboard's check-ins open: empty.
  await backend.turn(coach);
  coach
    ..open(coachSubmittedCheckinsProvider)
    ..open(clientCheckinsProvider);
  expect(await coach.read(coachSubmittedCheckinsProvider.future), isEmpty);
  expect(await coach.read(clientCheckinsProvider.future), isEmpty);

  // ── J9 · ClientC: /checkins → Start check-in → the form ──────────────────
  await backend.turn(client);
  await _mountClient(t, client);
  await _until(t, 'the check-in hub', () => shown('Start check-in'));
  await ready(t, 'j09_hub', hold: const Duration(seconds: 6));
  await _tap(t, find.text('Start check-in'));
  await _until(t, 'the weekly form',
      () => shown("How's your mood?") && _submitButton().evaluate().isNotEmpty);
  // The button names the coach once the coach is read (FIT-004).
  await waitFor(t, () => find.textContaining('Send to ').evaluate().isNotEmpty,
      timeout: const Duration(seconds: 10));
  mark('STATE j09 submit label="${t.widget<Text>(_submitButton().first).data}"');

  // Fill it: mood Great (4), energy 2 of 5, notes.
  await _tap(t, find.text('Great'));
  await _tap(t, find.bySemanticsLabel('Energy Level 2 of 5'));
  await t.enterText(_fieldWithHint('Anything your coach should know today...'),
      _notes);
  await t.pump(const Duration(milliseconds: 300));
  expect(_selected(t, 'Energy Level 2 of 5'), isTrue,
      reason: 'premise: energy 2 chosen');
  expect(_selected(t, 'Great'), isTrue, reason: 'premise: mood Great chosen');
  await ready(t, 'j09_form_filled', hold: const Duration(seconds: 6));

  // J9 PASS "offline → a failure message, the form keeps its values".
  backend.offline = true;
  await _tap(t, _submitButton().first);
  await _until(t, 'the save failure is said',
      () => shown('Failed to save. Please try again.'));
  expect(backend.rows('weekly_checkins'), isEmpty,
      reason: 'nothing was stored');
  expect(find.text('Weekly Check-In Complete!'), findsNothing,
      reason: '"submitted" is never said for a check-in that did not save');
  expect(find.text(_notes), findsOneWidget, reason: 'the notes are kept');
  expect(_selected(t, 'Energy Level 2 of 5'), isTrue,
      reason: 'the energy answer is kept');
  expect(_selected(t, 'Great'), isTrue, reason: 'the mood answer is kept');
  expect(_submitButton(), findsWidgets, reason: 'the form is still offered');
  mark('STATE j09 offline: failure said, notes kept, nothing stored');
  await ready(t, 'j09_offline_failure', hold: const Duration(seconds: 6));

  // J9 PASS "'submitted' only when saved": back online, the same answers.
  backend.offline = false;
  await _snackGone(t);
  await _tap(t, _submitButton().first);
  await _until(t, 'the success dialog',
      () => shown('Weekly Check-In Complete!'));
  final row = backend.rows('weekly_checkins').single;
  expect(row['status'], 'submitted');
  expect(row['user_id'], clientC);
  expect(row['coach_id'], coachA,
      reason: 'the first submission names the one active coach');
  expect(row['energy_level'], 2);
  expect(row['notes'], _notes);
  expect(row['submitted_at'], endsWith('Z'));
  mark('STATE j09 saved id=${row['id']} week=${row['week_number']}');
  await ready(t, 'j09_submitted', hold: const Duration(seconds: 6));
  // QA F1: the dialog's own. After the save the page under the dialog
  // rebuilds into its "already checked in" state, which has a Back to Home
  // of its own (daily_checkin_screen.dart:292 vs :825); a dialog route is
  // not opaque, so an unscoped finder meets both (as
  // m24_i4_ea02_checkin_done_dialog_reachable_at_large_text_test.dart:326-328).
  await _tap(t, _inDialog(find.text('Back to Home')));
  await _until(t, 'back on Home', () => shown(_homeStandIn));
  await _unmount(t);

  // ── J10 authorization · CoachB, FAKE-RULE LEVEL ONLY ────────────────────
  // What this proves: the app's handling under CN-1's EMULATED RLS
  // (m32_cn1_backend.dart canSee/canUpdate) for a coach never linked to
  // ClientC. It does NOT prove QA's policies refuse CoachB: QA RLS is proven
  // only by the live walkthrough or the live suite. An ended or pending
  // coach (the G-1 class) is not tried here.
  await backend.turn(other);
  await _mountCoachReview(t, other);
  await _until(t, "CoachB's queue is empty (fake rule)",
      () => shown('No check-in selected'));
  expect(find.textContaining('Cara'), findsNothing,
      reason: 'fake-rule level: CN-1 emulated RLS hides the row');
  await ready(t, 'j10_coachb_empty_queue', hold: const Duration(seconds: 6));
  await _unmount(t);
  // The screen offers CoachB nothing to send; CoachB's direct attempt (the
  // screen's own service call) is refused by the fake's update rule and
  // reported as a failure. The service also returns false on a thrown error,
  // so the request is checked to have reached the fake as CoachB's PATCH;
  // whether the fake answered 0 rows or an error is not distinguished here.
  final callsBefore = backend.calls.length;
  final byB = await WeeklyCheckinService().submitCoachFeedback(
      checkinId: row['id'] as String,
      message: 'Not my client',
      recommendations: const [],
      coachName: 'Blake Reyes');
  expect(byB, isFalse,
      reason: 'J10 (fake-rule level): a refused update is reported as a '
          'failure, not success');
  expect(backend.calls.skip(callsBefore),
      contains('PATCH weekly_checkins:$coachB'),
      reason: "premise: CoachB's update reached the fake as CoachB");
  expect(backend.rows('weekly_checkins').single['status'], 'submitted');
  expect(
      backend.rows('notifications', {'recipient_id': clientC, 'type': 'checkin'}),
      isEmpty);

  // ── J9 · CoachA, with the queue and dashboard open ──────────────────────
  final told = await backend.turn(coach);
  expect([for (final n in told) n['type']], contains('weekly_checkins'));
  expect(
      told.firstWhere((n) => n['type'] == 'weekly_checkins')['title'],
      'Cara submitted Week ${row['week_number']} check-in');
  final queue = await coach.read(coachSubmittedCheckinsProvider.future);
  expect([for (final q in queue) q['id']], [row['id']],
      reason: "J9: CoachA's queue shows it on delivery");
  expect(await coach.read(clientCheckinsProvider.future), hasLength(1),
      reason: "J9: the dashboard's check-ins show it on delivery");

  // ── J10 · CoachA opens the review screen ────────────────────────────────
  await _mountCoachReview(t, coach);
  await _until(t, "ClientC's check-in is open",
      () => find.textContaining('Cara').evaluate().isNotEmpty && shown('Send'));
  expect(find.text('No check-in selected'), findsNothing);
  await ready(t, 'j10_review_open', hold: const Duration(seconds: 6));
  await t.enterText(
      _fieldWithHint("Write feedback for this client's week..."), _reply);
  await t.pump(const Duration(milliseconds: 300));

  // J10 PASS "'Feedback submitted' only when saved": first with the
  // connection down.
  backend.offline = true;
  await _tap(t, find.text('Send'));
  await _until(t, 'the send failure is said',
      () => shown('Failed to submit feedback. Try again.'));
  expect(find.text('Feedback submitted!'), findsNothing);
  expect(backend.rows('weekly_checkins').single['status'], 'submitted');
  expect(find.text(_reply), findsOneWidget, reason: 'the draft is kept');
  mark('STATE j10 offline: failure said, draft kept, nothing written');
  await ready(t, 'j10_send_failed', hold: const Duration(seconds: 6));

  backend.offline = false;
  await _snackGone(t);
  await _tap(t, find.text('Send'));
  await _until(t, 'Feedback submitted!', () => shown('Feedback submitted!'));
  final reviewed = backend.rows('weekly_checkins').single;
  expect(reviewed['status'], 'reviewed');
  expect(reviewed['feedback_message'], _reply);
  expect(reviewed['reviewed_at'], endsWith('Z'));
  await _until(t, 'left for the dashboard', () => shown(_coachDashboardStandIn));
  mark('STATE j10 reviewed coach_name="${reviewed['coach_name']}"');
  await ready(t, 'j10_feedback_submitted', hold: const Duration(seconds: 6));
  await _unmount(t);

  // ── J10 · ClientC is told, and sees the reply on the check-in ───────────
  final arrived = await backend.turn(client);
  final ready10 = arrived.where((n) => n['type'] == 'checkin').toList();
  expect([for (final n in ready10) n['title']], ['Coach Feedback Ready']);
  // STAND-IN (reopen): the hub is opened after delivery — see the header.
  await _mountClient(t, client);
  await _until(t, 'the hub row says the coach replied',
      () => find.textContaining('replied').evaluate().isNotEmpty);
  expect(find.textContaining('Awaiting reply'), findsNothing);
  await ready(t, 'j10_hub_replied', hold: const Duration(seconds: 6));
  await _tap(t, find.textContaining('replied').first);
  await _until(t, 'the reply on the check-in', () => shown(_reply));
  mark('STATE j10 client sees the reply');
  await ready(t, 'j10_client_detail', hold: const Duration(seconds: 6));
  await _unmount(t);

  // The review is the client's and CoachA's only.
  expect(
      [
        for (final n in backend.rows('notifications'))
          if (n['type'] == 'checkin') n['recipient_id']
      ],
      [clientC]);
  mark('STATE beta_j09_j10 overflows=${overflows.length}');
}
