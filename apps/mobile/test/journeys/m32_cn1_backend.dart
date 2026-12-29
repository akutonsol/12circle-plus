// M32 CN-1 · one shared fake backend for the mocked two-actor walkthrough
// tests (journeys 5–8, 9–10, 12–13).
//
// WHAT IT IS. An in-memory PostgREST behind the REAL supabase_flutter client
// (`Supabase.initialize(httpClient: …)`). Every request is answered as the
// user its bearer token names, so a coach and a client writing to and reading
// from it see each other's rows exactly as far as the policies below allow.
// Rows persist across actors for the life of the test file.
//
// TWO ACTORS. Each actor is a [Device]: its own ProviderContainer (its own
// app), with `currentUserProvider` fixed to that actor, so switching the
// singleton Supabase session to the other actor does NOT re-read anything on
// this device — what it holds stays held, as it would on a second phone. The
// singleton session is signed in as whoever acts ([CnBackend.turn]); nothing
// is read or written outside a turn.
//
// LIVE DELIVERY. What realtime would deliver is delivered at the start of the
// receiving actor's turn, deterministically:
//   * [Device.deliverTicks] — a `tableTickerProvider` tick for every table
//     written since the device last heard (what `watchTableChanges` listens
//     to);
//   * [Device.deliverNotifications] — every notification row addressed to the
//     device's actor that it has not seen, handed to the app's own
//     `refreshForNotification` (what `NotificationWatcher` does with a new
//     row). This shortcut skips the watcher's stream, priming and account
//     checks; those are driven for real once, in the j05_j08 file's "watcher
//     stream" test, through [CnRealtime] (a fake realtime socket the real
//     RealtimeClient talks to, which pushes every notification INSERT to the
//     channels whose `recipient_id=eq.` filter it matches).
//
// POLICIES. The read/write rules emulated are QA's today (applied through 192;
// see each rule's note). Rules that only unapplied migrations add (185, 193,
// 195, 196/197, 200, 203, 209) are NOT emulated; a test that would depend on
// one says so and asserts nothing about it. A table this fake has no rule for
// is refused: any request to it is recorded in [CnBackend.unsupported] and
// answered 501, never treated as world-readable.
//
// COLUMNS (M33 PK-8). Every table these journeys write has its columns, NOT
// NULL facts and defaults encoded from the migrations ([CnBackend.schema]):
// a write naming a column QA lacks is refused 400 PGRST204, and one leaving
// a NOT NULL column null is refused 400 23502. Reads (select lists, filters,
// order) are NOT column-checked. A workout_set_logs INSERT with a null, empty
// or all-space set_id is refused 400 P0001, as QA's BEFORE INSERT trigger
// trg_workout_set_logs_require_identity (120:84-101) does (M34 · EC).
//
// SERVER TRIGGERS emulated (each AFTER-trigger inserts as the definer, so
// may_notify does not apply to it):
//   * trg_notify_coach_on_checkin (004:137-167) — on INSERT of a check-in that
//     names a coach; title and body exactly as 004 builds them.
//   * notify_on_workout_complete (004:110-132, body redefined by 026:7-45;
//     kept as the one authoritative trigger by 129:122-125) — on a
//     workout_sessions UPDATE into `completed`: a `workout` row to the member,
//     and a `client_workout` row to their active coach. The app writes
//     `workout_title`, never `workout_name`, so both texts use 026's
//     fallbacks. `refreshForNotification` has no case for either type
//     (notification_watcher.dart:45-87), so on QA they add no refresh path:
//     the coach's live update in J8 is the workout_sessions tick alone, and
//     J8 asserts that.
//   * BEFORE UPDATE checks: trg_relationship_integrity (113:131-177) and
//     trg_checkin_authorship (114:60-108), both raising 42501 → 403.
// NOT emulated: insert_notification()'s own body, PR detection (129:130-133),
// points/score RPCs (answered, no effect) and the points table daily_scores
// (refused, [CnBackend.refusedSideEffects]) — none of these journeys asserts
// points; OD-22 — and every may_notify arm but the coach link (the others
// need tables these journeys never write: conversations, calls, teams, posts,
// classes — a notification that would rely on one is refused here).
//
// Anything this fake does not understand (a filter operator, an embed, a
// table) is recorded in [CnBackend.unsupported] and answered 501 — never
// guessed — and every test asserts the list is empty.

import 'dart:async';
import 'dart:convert';
import 'dart:io' show File;

import 'package:circle_fitness/core/notifications/notification_watcher.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' show expect, isNot;
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

// ── Actors ───────────────────────────────────────────────────────────────────
const coachA = 'cc000000-0000-4000-8000-00000000000a';
const coachB = 'cc000000-0000-4000-8000-00000000000b';
const clientC = 'c1000000-0000-4000-8000-00000000000c';
const clientD = 'c1000000-0000-4000-8000-00000000000d';

typedef Row = Map<String, dynamic>;

class CnBackend extends http.BaseClient {
  final Map<String, List<Row>> tables = {};

  /// Requests this fake could not answer faithfully (see the file header).
  final unsupported = <String>[];

  /// `METHOD table:<who>` of every REST/RPC request, in order.
  final calls = <String>[];

  /// Every table write, in order (the realtime feed).
  final changes = <String>[];

  /// Edge Functions a test stands in for, by name: (caller, body) → answer.
  /// None by default: an unlisted function is unsupported, not guessed.
  final functions = <String, Object? Function(String who, Map body)>{};

  /// A paid plan a test STATES for an account, which `client_plan` then
  /// answers (when no active coaching link outranks it). How QA derives a
  /// self- or AI-guided plan (subscriptions, coaching mode) is not modelled
  /// here, so a test that needs one says so instead of the fake guessing.
  final statedPlans = <String, String>{};

  int _ids = 0;
  DateTime _last = DateTime.utc(2000);

  List<Row> table(String name) => tables.putIfAbsent(name, () => <Row>[]);

  /// Empty tables and logs, for the next test.
  void reset() {
    tables.clear();
    functions.clear();
    statedPlans.clear();
    unsupported.clear();
    calls.clear();
    changes.clear();
    realtime.pushed.clear();
    refused.clear();
    offline = false;
  }

  /// A server `now()`: real time, strictly increasing between calls.
  String now() {
    var t = DateTime.now().toUtc();
    if (!t.isAfter(_last)) t = _last.add(const Duration(microseconds: 1));
    _last = t;
    return t.toIso8601String();
  }

  String _newId(String table) => '$table-${++_ids}';

  /// Seeds a profile (user_profiles; public_profiles is its public view).
  void seedProfile(String id,
      {required String first,
      required String last,
      required String role,
      String coachingMode = 'self_guided',
      String unitPreference = 'imperial'}) {
    table('user_profiles').add({
      'id': id,
      'first_name': first,
      'last_name': last,
      'email': '$first@example.test'.toLowerCase(),
      'role': role,
      'coaching_mode': coachingMode,
      'unit_preference': unitPreference,
      'onboarding_complete': true,
      'avatar_url': null,
      'coach_title': role == 'coach' ? 'Strength Coach' : null,
      'created_at': now(),
    });
  }

  /// Rows of [name] that match every pair of [where].
  List<Row> rows(String name, [Map<String, Object?> where = const {}]) => [
        for (final r in table(name))
          if (where.entries.every((e) => r[e.key] == e.value)) r
      ];

  // ── Who may see / change what (QA through 192) ────────────────────────────

  bool isActiveCoachOf(String who, Object? clientId) => table(
          'coach_client_relationships')
      .any((r) =>
          r['coach_id'] == who &&
          r['client_id'] == clientId &&
          r['status'] == 'active');

  /// The tables this fake has rules for. Anything else is refused (501 and
  /// recorded), so an unmodelled read can never come back as data.
  static const modelled = {
    'coach_client_relationships', 'notifications', 'user_profiles',
    'public_profiles', 'workout_programs', 'program_workouts',
    'workout_program_assignments', 'workout_sessions', 'workout_set_logs',
    'weekly_checkins', 'subscriptions', 'payments', 'client_nutrition_plans',
  };

  /// COLUMNS (M33 PK-8). The columns, NOT NULL facts and defaults of every
  /// table these journeys write, in QA's shape (migrations through 192, the
  /// frontier this fake emulates), each cited to its migration file:line. A
  /// write to one of these tables is refused, as PostgREST / Postgres refuse
  /// it, when it
  ///   * names a column the table does not have → 400 PGRST204 (checked
  ///     before anything else, even when no row would match);
  ///   * INSERTs without a [CnTable.required] column, or with an explicit
  ///     null in any [CnTable.notNull] one → 400 23502 (after the insert
  ///     policy, which Postgres checks first: ExecInsert runs the RLS WITH
  ///     CHECK before ExecConstraints);
  ///   * UPDATEs a [CnTable.notNull] column to null → 400 23502 (after the
  ///     BEFORE UPDATE triggers and WITH CHECK);
  ///   * INSERTs a row a BEFORE INSERT trigger refuses → 400 P0001
  ///     ([insertTriggerRefusal]; before the insert policy).
  /// Omitted columns take their declared default. A server-side insert
  /// ([serverInsert]: a trigger or a test's seed) that breaks these rules is
  /// a test bug and throws [StateError].
  ///
  /// Columns only unapplied migrations add are NOT columns here (a write
  /// naming one fails on QA): coach_client_relationships.activated_by
  /// (193:38-39) and .was_active (209:726-727), notifications.actor_id
  /// (209:120-121), workout_set_logs.library_exercise_id (227:180-182).
  ///
  /// Tables read but never written by these journeys (user_profiles,
  /// public_profiles, subscriptions, payments, client_nutrition_plans) have
  /// no entry: their inserts are refused by policy regardless, and their
  /// columns are not checked.
  static const schema = <String, CnTable>{
    // 000:113-123 (coach_id, client_id NOT NULL; status, initiated_by NOT
    // NULL with defaults), 001:52-54, 025:10-19, 038:17-18 (client_source
    // NOT NULL DEFAULT 'marketplace').
    'coach_client_relationships': CnTable({
      'id': CnTable.uuid,
      'coach_id': CnTable.none,
      'client_id': CnTable.none,
      'status': 'pending',
      'initiated_by': 'client',
      'invite_email': null,
      'invite_token': null,
      'created_at': CnTable.now,
      'activated_at': null,
      'request_message': null,
      'invite_id': null,
      'pending_at': null,
      'monthly_price': null,
      'specialty': 'general',
      'cancelled_by': null,
      'cancel_reason': null,
      'cancel_reason_custom': null,
      'cancelled_at': null,
      'client_source': 'marketplace',
    }, notNull: {
      'id', 'coach_id', 'client_id', 'status', 'initiated_by', 'client_source',
    }),
    // 004:7-16 (title NOT NULL, no default; type, body, read NOT NULL with
    // defaults).
    'notifications': CnTable({
      'id': CnTable.uuid,
      'recipient_id': null,
      'type': 'general',
      'title': CnTable.none,
      'body': '',
      'read': false,
      'data': null,
      'created_at': CnTable.now,
    }, notNull: {'id', 'type', 'title', 'body', 'read'}),
    // 001:69-79 (name NOT NULL), 093:14-17.
    'workout_programs': CnTable({
      'id': CnTable.uuid,
      'coach_id': null,
      'name': CnTable.none,
      'description': null,
      'goal': null,
      'difficulty': 'intermediate',
      'duration_weeks': 12,
      'is_template': true,
      'created_at': CnTable.now,
      'strategy': null,
      'plan': null,
      'program_version': 1,
      'engine_generated': false,
    }, notNull: {'id', 'name'}),
    // 001:81-91 (week_number, day_of_week, title NOT NULL; no created_at).
    'program_workouts': CnTable({
      'id': CnTable.uuid,
      'program_id': null,
      'week_number': CnTable.none,
      'day_of_week': CnTable.none,
      'title': CnTable.none,
      'description': null,
      'estimated_minutes': 45,
      'exercises': <Object?>[],
      'sort_order': 0,
    }, notNull: {'id', 'week_number', 'day_of_week', 'title'}),
    // 001:93-102 (nothing required; no created_at).
    'workout_program_assignments': CnTable({
      'id': CnTable.uuid,
      'program_id': null,
      'client_id': null,
      'coach_id': null,
      'start_date': CnTable.today,
      'current_week': 1,
      'status': 'active',
      'assigned_at': CnTable.now,
    }, notNull: {'id'}),
    // 001:145-156 (workout_title NOT NULL; no created_at), 005:71-75,
    // 053:8-9, 103:25-38, 105:15-16, 107:22-24, 108:30-46 (started_at NOT
    // NULL DEFAULT now()).
    'workout_sessions': CnTable({
      'id': CnTable.uuid,
      'user_id': null,
      'workout_title': CnTable.none,
      'program_workout_id': null,
      'started_at': CnTable.now,
      'completed_at': null,
      'status': 'in_progress',
      'progress_data': <String, Object?>{},
      'duration_seconds': 0,
      'calories_burned': 0,
      'workout_name': null,
      'total_exercises': 0,
      'total_sets': 0,
      'completed_sets': 0,
      'idle_seconds': 0,
      'workout_id': null,
      'workout_snapshot': null,
      'elapsed_seconds': 0,
      'warmup_acknowledged_at': null,
      'current_exercise_id': null,
      'current_set_id': null,
    }, notNull: {'id', 'workout_title', 'started_at'}),
    // 001:158-169 (exercise_name, set_number NOT NULL; no created_at),
    // 005:78-79, 104:17-18 (completed NOT NULL DEFAULT true), 106:20-21,
    // 120:38-39. set_id is nullable as a column (no default) but required on
    // INSERT by trg_workout_set_logs_require_identity (120:84-101): see
    // [insertTriggerRefusal] (P0001, not 23502; blank refused too).
    'workout_set_logs': CnTable({
      'id': CnTable.uuid,
      'session_id': null,
      'user_id': null,
      'exercise_name': CnTable.none,
      'set_number': CnTable.none,
      'reps': null,
      'weight_kg': null,
      'rpe': null,
      'notes': null,
      'logged_at': CnTable.now,
      'exercise_id': null,
      'tempo': null,
      'completed': true,
      'set_id': null,
      'exercise_instance_id': null,
    }, notNull: {'id', 'exercise_name', 'set_number', 'completed'}),
    // 000:146-162 (user_id, week_number, week_start_date NOT NULL, no
    // default; status, created_at NOT NULL with defaults), 001:32-39.
    'weekly_checkins': CnTable({
      'id': CnTable.uuid,
      'user_id': CnTable.none,
      'week_number': CnTable.none,
      'week_start_date': CnTable.none,
      'status': 'pending',
      'mood': null,
      'energy': null,
      'sleep_hours_avg': null,
      'overall_score': null,
      'submitted_at': null,
      'feedback_message': null,
      'feedback_recommendations': null,
      'reviewed_at': null,
      'coach_name': null,
      'created_at': CnTable.now,
      'coach_id': null,
      'weight_kg': null,
      'energy_level': null,
      'stress_level': null,
      'sleep_hours': null,
      'hunger_level': null,
      'compliance_percent': null,
      'notes': null,
    }, notNull: {
      'id', 'user_id', 'week_number', 'week_start_date', 'status', 'created_at',
    }),
  };

  /// The first key of [keys] that is not a column of [t] (null when all
  /// are, or when [t] has no [schema] entry).
  static String? unknownColumn(String t, Iterable<String> keys) {
    final s = schema[t];
    if (s == null) return null;
    for (final k in keys) {
      if (!s.columns.containsKey(k)) return k;
    }
    return null;
  }

  /// The first NOT NULL column an INSERT of [r] into [t] would leave null:
  /// a [CnTable.required] one absent or null, or any [CnTable.notNull] one
  /// sent as an explicit null (an explicit null does not take the default).
  static String? insertNull(String t, Row r) {
    final s = schema[t];
    if (s == null) return null;
    for (final c in s.required) {
      if (r[c] == null) return c;
    }
    for (final c in s.notNull) {
      if (r.containsKey(c) && r[c] == null) return c;
    }
    return null;
  }

  /// The message of the BEFORE INSERT trigger that refuses [r] as a row of
  /// [t] (Postgres RAISE EXCEPTION, SQLSTATE P0001), or null when none does.
  ///
  /// M34 · EC · QA-B #2: trg_workout_set_logs_require_identity
  /// (120:84-101) refuses `NEW.set_id IS NULL OR btrim(NEW.set_id) = ''`. It
  /// is a trigger, not a NOT NULL constraint: the code is P0001 (not 23502),
  /// a blank or all-space set_id is refused too, and it fires before the
  /// insert policy (ExecInsert runs BEFORE ROW triggers first) and also on
  /// an upsert's ON CONFLICT path (the proposed row is inserted first).
  /// btrim with one argument strips spaces only, so a tab or newline is NOT
  /// blank to it -- nor here.
  static String? insertTriggerRefusal(String t, Row r) {
    if (t != 'workout_set_logs') return null;
    final id = r['set_id'];
    if (id != null && '$id'.replaceAll(RegExp('^ +| +\$'), '').isNotEmpty) {
      return null;
    }
    String arg(Object? v) => v == null ? '<NULL>' : '$v';
    return 'workout_set_logs.set_id is required: a logged set must carry the '
        'identity of the set it records (session ${arg(r['session_id'])}, '
        'exercise ${arg(r['exercise_name'])}, set ${arg(r['set_number'])})';
  }

  /// The first NOT NULL column an UPDATE by [change] would set to null.
  static String? updateNull(String t, Row change) {
    final s = schema[t];
    if (s == null) return null;
    for (final c in s.notNull) {
      if (change.containsKey(c) && change[c] == null) return c;
    }
    return null;
  }

  /// Tables only a best-effort side effect touches — the check-in's points
  /// (ScoreService, after the save; OD-22 leaves points undecided). Not
  /// modelled and not guessed: every request is refused with 403 and logged
  /// in [refused], which the app reports and does not let fail the save
  /// (weekly_checkin_service.dart:263-282).
  static const refusedSideEffects = {'daily_scores'};

  /// `METHOD table:<who>` of every request to [refusedSideEffects].
  final refused = <String>[];

  /// `is_coach_profile` (113:58-70): the account holds role = coach.
  bool isCoachProfile(Object? id) =>
      rows('user_profiles', {'id': id, 'role': 'coach'}).isNotEmpty;

  /// `may_notify(recipient)` as QA has it (118:155-181, rewritten by
  /// 129:72-108 and 134:71-104): the sender itself, or a coach link in either
  /// direction, of ANY status. The other arms (a shared conversation, a booked
  /// call, an active team membership, a commented post, a shared class) need
  /// tables these journeys never write, and are not emulated: a notification
  /// that would rely on one is refused here, never guessed through.
  bool mayNotify(String who, Object? recipient) =>
      recipient == who ||
      table('coach_client_relationships').any((r) =>
          (r['coach_id'] == who && r['client_id'] == recipient) ||
          (r['client_id'] == who && r['coach_id'] == recipient));

  bool canSee(String t, Row r, String who) {
    switch (t) {
      case 'coach_client_relationships':
        return r['client_id'] == who || r['coach_id'] == who;
      case 'notifications':
        return r['recipient_id'] == who;
      case 'user_profiles':
        // Own row, or an ACTIVE client's (`is_active_coach_of`, 100/101).
        return r['id'] == who || isActiveCoachOf(who, r['id']);
      case 'workout_programs':
        return r['coach_id'] == who ||
            table('workout_program_assignments').any(
                (a) => a['program_id'] == r['id'] && a['client_id'] == who);
      case 'program_workouts':
        final p = table('workout_programs')
            .where((p) => p['id'] == r['program_id'])
            .firstOrNull;
        return p != null && canSee('workout_programs', p, who);
      case 'workout_program_assignments':
        return r['client_id'] == who || r['coach_id'] == who;
      case 'workout_sessions':
      case 'workout_set_logs':
      case 'weekly_checkins':
        // Own rows, or an active client's (100; 114 for check-ins).
        return r['user_id'] == who || isActiveCoachOf(who, r['user_id']);
      case 'subscriptions':
      case 'payments':
        return r['user_id'] == who;
      case 'client_nutrition_plans':
        // "coach client nutrition" (001:360; 185/231 not applied). Read only
        // by the check-in's derived compliance; no journey seeds a plan, so
        // compliance is NULL throughout. Writes are not modelled.
        return r['coach_id'] == who || r['client_id'] == who;
      default:
        return false; // unmodelled: refused before it gets here
    }
  }

  bool canInsert(String t, Row r, String who) {
    switch (t) {
      case 'coach_client_relationships':
        // 113:271-285 "relationship parties create": never with oneself, the
        // coach id names a coach profile, and either the client enrols itself
        // (initiated_by client, pending or active) or a coach opens a PENDING
        // invite it initiated.
        return r['coach_id'] != r['client_id'] &&
            isCoachProfile(r['coach_id']) &&
            ((r['client_id'] == who &&
                    r['initiated_by'] == 'client' &&
                    (r['status'] == 'pending' || r['status'] == 'active')) ||
                (r['coach_id'] == who &&
                    r['initiated_by'] == 'coach' &&
                    r['status'] == 'pending'));
      case 'notifications':
        // "notify a known counterparty" (118:178-181): WITH CHECK
        // may_notify(recipient_id). 209 is not applied.
        return mayNotify(who, r['recipient_id']);
      case 'workout_programs':
        return r['coach_id'] == who;
      case 'program_workouts':
        return table('workout_programs')
            .any((p) => p['id'] == r['program_id'] && p['coach_id'] == who);
      case 'workout_program_assignments':
        // 185 (assign only to an active client) is NOT on QA.
        return r['coach_id'] == who;
      case 'workout_sessions':
      case 'workout_set_logs':
      case 'weekly_checkins':
        return r['user_id'] == who;
      default:
        return false;
    }
  }

  /// The UPDATE policy's USING half: which rows an update may reach at all
  /// (others are filtered out silently, as RLS does).
  bool canUpdate(String t, Row r, String who) {
    switch (t) {
      case 'coach_client_relationships':
        // 113:292-297, pre-203: either party reaches its own row.
        return r['client_id'] == who || r['coach_id'] == who;
      case 'weekly_checkins':
        // 114: the member, or their ACTIVE coach.
        return r['user_id'] == who || isActiveCoachOf(who, r['user_id']);
      case 'workout_sessions':
      case 'workout_set_logs':
        return r['user_id'] == who;
      case 'workout_program_assignments':
        return r['coach_id'] == who;
      default:
        return false;
    }
  }

  static const _checkinCoachCols = [
    'feedback_message', 'feedback_recommendations', 'coach_name',
    'reviewed_at', 'coach_id', 'status',
  ];

  /// What the BEFORE UPDATE triggers and the policy's WITH CHECK say about
  /// [old] becoming [next] for [who]: null when allowed, else the reason (the
  /// request then fails 42501 / 403 and nothing is written).
  String? refuseUpdate(String t, Row old, Row next, String who) {
    final changed = {
      for (final k in {...old.keys, ...next.keys})
        if (jsonEncode(old[k]) != jsonEncode(next[k])) k
    };
    switch (t) {
      case 'coach_client_relationships':
        // trg_relationship_integrity (113:131-177).
        if (changed.contains('id') ||
            changed.contains('coach_id') ||
            changed.contains('client_id')) {
          return 'the parties of a relationship are immutable';
        }
        if (changed.contains('initiated_by')) return 'initiated_by is immutable';
        if (changed.contains('client_source')) return 'client_source is set by the server';
        if (changed.contains('invite_token')) return 'invite_token is not client-writable';
        // "relationship parties update" WITH CHECK (113:298-304): a coach may
        // leave a row active only when the CLIENT asked for it.
        final ok = next['client_id'] == who ||
            (next['coach_id'] == who &&
                (next['status'] != 'active' || next['initiated_by'] == 'client'));
        return ok ? null : 'new row violates row-level security policy';
      case 'weekly_checkins':
        // trg_checkin_authorship (114:60-108).
        if (changed.contains('id') || changed.contains('user_id')) {
          return 'id and user_id are immutable';
        }
        if (changed.isEmpty) return null;
        if (who == old['user_id']) {
          if (changed.any(_checkinCoachCols.take(5).contains)) {
            return 'coach review fields are not client-writable';
          }
          if (next['status'] == 'reviewed' && old['status'] != 'reviewed') {
            return 'a client cannot mark their own check-in reviewed';
          }
          return null;
        }
        final extra = changed.where((c) => !_checkinCoachCols.contains(c));
        return extra.isEmpty
            ? null
            : 'a coach may only write the review fields (attempted: ${extra.join(', ')})';
      default:
        return null;
    }
  }

  // ── Server-side effects ───────────────────────────────────────────────────

  /// [r] with every omitted column given its declared default ([schema]);
  /// a table with no entry gets an id and created_at, as before PK-8.
  Row _defaults(String t, Row r) {
    final s = schema[t];
    if (s == null) return {'id': _newId(t), 'created_at': now(), ...r};
    return {
      for (final e in s.columns.entries)
        if (!r.containsKey(e.key) && !identical(e.value, CnTable.none))
          e.key: switch (e.value) {
            CnTable.uuid => _newId(t),
            CnTable.now => now(),
            CnTable.today => now().substring(0, 10),
            final v => v,
          },
      ...r,
    };
  }

  /// [r] with its omitted CONSTANT defaults filled in: the row the insert
  /// policy sees (Postgres applies defaults before WITH CHECK). Ids and
  /// timestamps are left out — no policy here reads them — so a refused
  /// insert consumes no id.
  static Row _withConstantDefaults(String t, Row r) => {
        for (final e in (schema[t]?.columns ?? const <String, Object?>{})
            .entries)
          if (!r.containsKey(e.key) && e.value is! _Default) e.key: e.value,
        ...r,
      };

  /// `numeric::text` / `int::text` for the values these journeys write, or
  /// '—' (004's COALESCE) for NULL.
  static String _pgText(Object? v) => v == null
      ? '—'
      : (v is double && v == v.roundToDouble() ? '${v.toInt()}' : '$v');

  /// AFTER INSERT triggers that reach the other actor.
  void _afterInsert(String t, Row r) {
    if (t == 'weekly_checkins' && r['coach_id'] != null) {
      // trg_notify_coach_on_checkin (004:137-167): only when coach_id is set.
      final p = rows('user_profiles', {'id': r['user_id']}).firstOrNull;
      _insert('notifications', {
        'recipient_id': r['coach_id'],
        'type': 'weekly_checkins',
        'title': "${p?['first_name'] ?? p?['email'] ?? 'Your client'} submitted "
            "Week ${r['week_number'] ?? '?'} check-in",
        'body': 'Weight: ${_pgText(r['weight_kg'])}kg | '
            'Energy: ${_pgText(r['energy_level'])}/5 | '
            'Compliance: ${_pgText(r['compliance_percent'])}%',
        'data': {'checkin_id': r['id'], 'client_id': r['user_id']},
      });
    }
  }

  /// AFTER UPDATE triggers.
  void _afterUpdate(String t, Row old, Row r) {
    if (t == 'workout_sessions' &&
        r['status'] == 'completed' &&
        old['status'] != 'completed') {
      // notify_on_workout_complete (004:110-132, body 026:7-45).
      _insert('notifications', {
        'recipient_id': r['user_id'],
        'type': 'workout',
        'title': 'Workout complete! 💪',
        'body': 'Great work finishing ${r['workout_name'] ?? 'your session'}. '
            'Keep that momentum going!',
        'data': {'session_id': r['id'], 'duration_seconds': r['duration_seconds']},
      });
      // `... WHERE client_id = NEW.user_id AND status = 'active' LIMIT 1`.
      final coach = table('coach_client_relationships')
          .where((x) => x['client_id'] == r['user_id'] && x['status'] == 'active')
          .firstOrNull?['coach_id'];
      if (coach != null) {
        final p = rows('user_profiles', {'id': r['user_id']}).firstOrNull;
        final name =
            '${p?['first_name'] ?? ''} ${p?['last_name'] ?? ''}'.trim();
        _insert('notifications', {
          'recipient_id': coach,
          'type': 'client_workout',
          'title': '${name.isEmpty ? 'A client' : name} completed a workout',
          'body': '${name.isEmpty ? 'Your client' : name} just finished '
              '${r['workout_name'] ?? 'a session'}.',
          'data': {'client_id': r['user_id'], 'session_id': r['id']},
        });
      }
    }
  }

  /// A row written by the server itself (a trigger, a definer function, or
  /// a test's history seed): no policy applies, as for SECURITY DEFINER.
  /// Columns still do: an unknown or null-required column throws.
  Row serverInsert(String t, Row r) => _insert(t, r);

  Row _insert(String t, Row r) {
    final unknown = unknownColumn(t, r.keys);
    if (unknown != null) {
      throw StateError('server insert into $t names $unknown, '
          'which is not a column of $t (CnBackend.schema)');
    }
    final missing = insertNull(t, r);
    if (missing != null) {
      throw StateError('server insert into $t leaves NOT NULL $missing null');
    }
    final raised = insertTriggerRefusal(t, r);
    if (raised != null) {
      throw StateError('server insert into $t is refused by a trigger: $raised');
    }
    final row = _defaults(t, r);
    table(t).add(row);
    changes.add(t);
    if (t == 'notifications') realtime.inserted(row);
    _afterInsert(t, row);
    return row;
  }

  /// Applies [change] to [row] if the triggers and WITH CHECK allow it.
  String? _update(String t, Row row, Row change, String who) {
    final next = {...row, ...change};
    final refused = refuseUpdate(t, row, next, who);
    if (refused != null) return refused;
    final old = {...row};
    row.addAll(change);
    _afterUpdate(t, old, row);
    return null;
  }

  /// The realtime server end (see [CnRealtime]).
  final realtime = CnRealtime();

  Object? _rpc(String name, String who, Map body) {
    switch (name) {
      case 'client_plan':
        // QA today (pre-193): an ACTIVE coaching relationship answers
        // coach_guided, whoever activated it. Migration 193 / OD-13a decide
        // what a client-activated one gives; nothing here relies on that.
        final coached = table('coach_client_relationships').any((r) =>
            r['client_id'] == who && r['status'] == 'active');
        return coached ? 'coach_guided' : (statedPlans[who] ?? 'free');
      default:
        // Best-effort RPCs (points, scores): answered, no effect.
        return null;
    }
  }

  // ── HTTP ──────────────────────────────────────────────────────────────────

  /// An RPC / function body: a parameterless call sends `null`, or nothing.
  static Map _params(String body) =>
      body.isEmpty ? const {} : (jsonDecode(body) as Map?) ?? const {};

  static String who(http.BaseRequest r) {
    final parts = (r.headers['Authorization'] ?? '').split('.');
    if (parts.length != 3) return 'anon';
    final claims = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))));
    return (claims as Map)['sub'] as String;
  }

  /// The connection drops on every write: each POST/PATCH (and RPC) fails to
  /// connect (a ClientException, as package:http raises) and reaches nothing.
  /// Reads still answer: postgrest-dart retries a failed GET three times
  /// with 2/4/8 s waits, so a fully offline read would cost 14 s here, and
  /// the case these journeys assert is the save itself failing.
  bool offline = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    if (offline &&
        request.method != 'GET' &&
        request.method != 'HEAD' &&
        !u.path.startsWith('/auth/v1/')) {
      calls.add('OFFLINE ${request.method} ${u.path}');
      throw http.ClientException('Connection failed (offline)', u);
    }
    if (u.path.startsWith('/auth/v1/')) {
      return http.StreamedResponse(const Stream.empty(), 204, request: request);
    }
    final body = request is http.Request ? request.body : '';
    final me = who(request);
    if (u.path.startsWith('/rest/v1/rpc/')) {
      final name = u.path.substring('/rest/v1/rpc/'.length);
      calls.add('RPC $name:$me');
      return _json(_rpc(name, me, _params(body)), 200, request);
    }
    if (u.path.startsWith('/functions/v1/')) {
      final name = u.path.substring('/functions/v1/'.length);
      calls.add('FN $name:$me');
      final fn = functions[name];
      if (fn == null) {
        unsupported.add('function $name');
        return _json({'message': 'not emulated'}, 501, request);
      }
      return _json(fn(me, _params(body)), 200, request);
    }
    if (!u.path.startsWith('/rest/v1/')) {
      unsupported.add('${request.method} ${u.path}');
      return _json({'message': 'not emulated'}, 501, request);
    }
    final t = u.path.substring('/rest/v1/'.length);
    calls.add('${request.method} $t:$me');
    if (refusedSideEffects.contains(t)) {
      refused.add('${request.method} $t:$me');
      return _rls(request, 'not emulated: $t is refused (best-effort side effect)');
    }
    if (!modelled.contains(t)) {
      unsupported.add('table $t');
      return _json({'message': 'not emulated: table $t'}, 501, request);
    }
    try {
      return switch (request.method) {
        'GET' || 'HEAD' => _get(t, me, request),
        'POST' => _post(t, me, request, body),
        'PATCH' => _patch(t, me, request, body),
        _ => throw _Unsupported('${request.method} $t'),
      };
    } on _Unsupported catch (e) {
      unsupported.add(e.what);
      return _json({'message': 'not emulated: ${e.what}'}, 501, request);
    }
  }

  // public_profiles is a public view of user_profiles (101/110): no email.
  List<Row> _source(String t) => t == 'public_profiles'
      ? [
          for (final p in table('user_profiles'))
            {
              for (final k in const [
                'id', 'first_name', 'last_name', 'avatar_url', 'coach_title',
                'coach_bio', 'specialties', 'certifications',
                'pricing_monthly', 'years_experience', 'rating_avg',
              ])
                k: p[k],
            }
        ]
      : table(t);

  List<Row> _matching(String t, String me, Uri u) {
    final visible = [
      for (final r in _source(t))
        if (t == 'public_profiles' || canSee(t, r, me)) r
    ];
    return [
      for (final r in visible)
        if (_filtersMatch(r, u)) r
    ];
  }

  http.StreamedResponse _get(String t, String me, http.BaseRequest r) {
    final u = r.url;
    var found = _matching(t, me, u);
    found = _ordered(found, u.queryParameters['order']);
    final offset = int.tryParse(u.queryParameters['offset'] ?? '') ?? 0;
    final limit = int.tryParse(u.queryParameters['limit'] ?? '');
    final page = found.skip(offset).take(limit ?? found.length).toList();
    final shaped = [
      for (final row in page) _project(t, row, u.queryParameters['select'], me)
    ];
    final headers = <String, String>{'content-type': 'application/json'};
    if (r.headers['Prefer']?.contains('count=') ?? false) {
      headers['content-range'] =
          found.isEmpty ? '*/0' : '$offset-${offset + page.length - 1}/${found.length}';
    }
    if (r.method == 'HEAD') {
      return http.StreamedResponse(const Stream.empty(), 200,
          request: r, headers: headers);
    }
    if (_wantsObject(r)) {
      return shaped.length == 1
          ? _json(shaped.single, 200, r)
          : _notOne(shaped.length, r);
    }
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(shaped))), 200,
        request: r, headers: headers);
  }

  /// `.single()` (and `.maybeSingle()` on a write) ask for one object.
  static bool _wantsObject(http.BaseRequest r) =>
      r.headers['Accept']?.contains('vnd.pgrst.object') ?? false;

  /// PostgREST's answer when one object was asked for and [n] != 1 rows
  /// matched: 406 PGRST116 (a write is then rolled back, see callers). The
  /// wording is PostgREST 12's. postgrest-dart's maybeSingle() turns a 406
  /// into null only for the older "Results contain 0 rows" wording, so here a
  /// write's `.maybeSingle()` that matched nothing throws. QA's PostgREST
  /// version is not checked by this package (no QA access); with the older
  /// wording the same call answers null instead. The journeys rely only on
  /// either being "not saved" (J10's CoachB review: `ok == false`).
  http.StreamedResponse _notOne(int n, http.BaseRequest r) => _json({
        'code': 'PGRST116',
        'details': 'The result contains $n rows',
        'hint': null,
        'message': 'Cannot coerce the result to a single JSON object',
      }, 406, r);

  http.StreamedResponse _post(
      String t, String me, http.BaseRequest r, String body) {
    final u = r.url;
    final decoded = jsonDecode(body);
    final incoming = [
      for (final m in (decoded is List ? decoded : [decoded]))
        Map<String, dynamic>.from(m as Map)
    ];
    final prefer = r.headers['Prefer'] ?? '';
    final upsert = prefer.contains('resolution=merge-duplicates');
    final conflict = (u.queryParameters['on_conflict'] ?? '')
        .split(',')
        .where((c) => c.isNotEmpty)
        .toList();
    // PostgREST checks the payload's columns against the schema cache
    // before the statement runs: one unknown column refuses all rows.
    for (final row in incoming) {
      final unknown = unknownColumn(t, row.keys);
      if (unknown != null) return _noColumn(r, t, unknown);
    }
    if (_wantsObject(r) && incoming.length != 1) {
      return _notOne(incoming.length, r);
    }
    final written = <Row>[];
    for (final row in incoming) {
      // BEFORE INSERT triggers fire first, on the proposed row, whether or
      // not it then conflicts ([insertTriggerRefusal]).
      final raised = insertTriggerRefusal(t, row);
      if (raised != null) return _raised(r, raised);
      Row? existing;
      if (upsert && conflict.isNotEmpty) {
        existing = table(t)
            .where((x) => conflict.every((c) => '${x[c]}' == '${row[c]}'))
            .firstOrNull;
      }
      if (existing != null) {
        // ON CONFLICT DO UPDATE: the UPDATE policy and BEFORE UPDATE
        // triggers apply (a row the caller cannot reach is an RLS error),
        // then NOT NULL.
        if (!canUpdate(t, existing, me)) return _rls(r, 'row-level security');
        final refused = refuseUpdate(t, existing, {...existing, ...row}, me);
        if (refused != null) return _rls(r, refused);
        final nulled = updateNull(t, row);
        if (nulled != null) return _notNull(r, t, nulled);
        _update(t, existing, row, me);
        changes.add(t);
        written.add(existing);
      } else {
        // The policy sees the row with its defaults (Postgres fills them
        // before WITH CHECK), and runs before NOT NULL (ExecInsert).
        if (!canInsert(t, _withConstantDefaults(t, row), me)) {
          return _rls(r, 'new row violates row-level security policy');
        }
        final missing = insertNull(t, row);
        if (missing != null) return _notNull(r, t, missing);
        written.add(_insert(t, row));
      }
    }
    return _written(t, me, r, written, 201);
  }

  http.StreamedResponse _rls(http.BaseRequest r, String why) =>
      _json({'code': '42501', 'message': why}, 403, r);

  /// PostgREST 12's answer to a payload naming a column [t] lacks.
  http.StreamedResponse _noColumn(http.BaseRequest r, String t, String col) =>
      _json({
        'code': 'PGRST204',
        'details': null,
        'hint': null,
        'message': "Could not find the '$col' column of '$t' in the schema cache",
      }, 400, r);

  /// A trigger's RAISE EXCEPTION (SQLSTATE P0001), as PostgREST relays it.
  http.StreamedResponse _raised(http.BaseRequest r, String message) =>
      _json({
        'code': 'P0001',
        'details': null,
        'hint': 'See docs/WORKOUT_DOMAIN_CONTRACT.md §4.',
        'message': message,
      }, 400, r);

  /// Postgres's not_null_violation, as PostgREST relays it.
  http.StreamedResponse _notNull(http.BaseRequest r, String t, String col) =>
      _json({
        'code': '23502',
        'details': null,
        'hint': null,
        'message': 'null value in column "$col" of relation "$t" violates '
            'not-null constraint',
      }, 400, r);

  http.StreamedResponse _patch(
      String t, String me, http.BaseRequest r, String body) {
    final change = Map<String, dynamic>.from(jsonDecode(body) as Map);
    // Checked against the schema cache first, even if no row matches.
    final unknown = unknownColumn(t, change.keys);
    if (unknown != null) return _noColumn(r, t, unknown);
    final hit = [
      for (final row in _matching(t, me, r.url))
        if (canUpdate(t, row, me)) row
    ];
    // One object asked for and not exactly one row: refused, nothing written
    // (PostgREST rolls the statement back).
    if (_wantsObject(r) && hit.length != 1) return _notOne(hit.length, r);
    // A trigger or WITH CHECK failure aborts the whole statement.
    for (final row in hit) {
      final refused = refuseUpdate(t, row, {...row, ...change}, me);
      if (refused != null) return _rls(r, refused);
    }
    // Then NOT NULL, on a row the statement actually reaches.
    final nulled = hit.isEmpty ? null : updateNull(t, change);
    if (nulled != null) return _notNull(r, t, nulled);
    for (final row in hit) {
      _update(t, row, change, me);
    }
    if (hit.isNotEmpty) changes.add(t);
    return _written(t, me, r, hit, 200);
  }

  http.StreamedResponse _written(String t, String me, http.BaseRequest r,
      List<Row> written, int status) {
    final select = r.url.queryParameters['select'];
    if (select == null) {
      return http.StreamedResponse(const Stream.empty(), 204, request: r);
    }
    final shaped = [for (final w in written) _project(t, w, select, me)];
    return _json(_wantsObject(r) ? shaped.single : shaped,
        status == 201 ? 201 : 200, r);
  }

  // ── Filters, order, projection ────────────────────────────────────────────

  static const _reserved = {'select', 'order', 'limit', 'offset', 'on_conflict', 'columns'};

  bool _filtersMatch(Row row, Uri u) {
    for (final entry in u.queryParametersAll.entries) {
      if (_reserved.contains(entry.key)) continue;
      for (final f in entry.value) {
        if (!_one(row[entry.key], f, entry.key)) return false;
      }
    }
    return true;
  }

  bool _one(Object? v, String f, String col) {
    final dot = f.indexOf('.');
    if (dot < 0) throw _Unsupported('filter $col=$f');
    final op = f.substring(0, dot);
    final arg = f.substring(dot + 1);
    int cmp() {
      final a = v is num ? v : num.tryParse('$v');
      final b = num.tryParse(arg);
      if (a != null && b != null) return a.compareTo(b);
      return '$v'.compareTo(arg);
    }

    switch (op) {
      case 'eq':
        return v != null && '$v' == arg;
      case 'neq':
        return v != null && '$v' != arg;
      case 'gt':
        return v != null && cmp() > 0;
      case 'gte':
        return v != null && cmp() >= 0;
      case 'lt':
        return v != null && cmp() < 0;
      case 'lte':
        return v != null && cmp() <= 0;
      case 'is':
        if (arg == 'null') return v == null;
        if (arg == 'true') return v == true;
        if (arg == 'false') return v == false;
        throw _Unsupported('filter $col=$f');
      case 'in':
        final inner = arg.substring(1, arg.length - 1);
        final values = inner.isEmpty
            ? const <String>[]
            : inner.split(',').map((s) => s.replaceAll('"', '')).toList();
        return v != null && values.contains('$v');
      default:
        throw _Unsupported('filter $col=$f');
    }
  }

  List<Row> _ordered(List<Row> rows, String? order) {
    if (order == null || order.isEmpty) return rows;
    final keys = [
      for (final part in order.split(','))
        (() {
          final bits = part.split('.');
          return (
            col: bits[0],
            desc: bits.contains('desc'),
            nullsFirst: bits.contains('nullsfirst'),
            nullsLast: bits.contains('nullslast'),
          );
        })()
    ];
    final out = [...rows];
    out.sort((a, b) {
      for (final k in keys) {
        final x = a[k.col], y = b[k.col];
        if (x == null && y == null) continue;
        // PostgreSQL: NULLS LAST for ASC, NULLS FIRST for DESC by default.
        final nullsFirst = k.nullsFirst || (!k.nullsLast && k.desc);
        if (x == null) return nullsFirst ? -1 : 1;
        if (y == null) return nullsFirst ? 1 : -1;
        final c = (x is num && y is num) ? x.compareTo(y) : '$x'.compareTo('$y');
        if (c != 0) return k.desc ? -c : c;
      }
      return 0;
    });
    return out;
  }

  static List<String> _topLevel(String s) {
    final out = <String>[];
    var depth = 0, start = 0;
    for (var i = 0; i < s.length; i++) {
      final ch = s[i];
      if (ch == '(') depth++;
      if (ch == ')') depth--;
      if (ch == ',' && depth == 0) {
        out.add(s.substring(start, i));
        start = i + 1;
      }
    }
    out.add(s.substring(start));
    return [for (final p in out) if (p.trim().isNotEmpty) p.trim()];
  }

  Row _project(String t, Row row, String? select, String me) {
    final sel = (select ?? '*').replaceAll(RegExp(r'\s+'), '');
    final out = <String, dynamic>{};
    for (final token in _topLevel(sel)) {
      final paren = token.indexOf('(');
      if (paren >= 0) {
        var head = token.substring(0, paren);
        final inner = token.substring(paren + 1, token.length - 1);
        String? alias;
        if (head.contains(':')) {
          alias = head.split(':').first;
          head = head.split(':').last;
        }
        final name = head.split('!').first;
        out[alias ?? name] = _embed(t, row, name, inner, me);
        continue;
      }
      if (token == '*') {
        out.addAll(row);
        continue;
      }
      final parts = token.split(':');
      final col = parts.last.split('::').first;
      out[parts.length > 1 ? parts.first : col] = row[col];
    }
    return out;
  }

  Object? _embed(String t, Row row, String name, String inner, String me) {
    Row? one(String table, Object? id) {
      final r = _source(table).where((x) => x['id'] == id).firstOrNull;
      if (r == null || !(table == 'public_profiles' || canSee(table, r, me))) {
        return null;
      }
      return _project(table, r, inner, me);
    }

    switch ((t, name)) {
      case ('workout_program_assignments', 'workout_programs'):
        return one('workout_programs', row['program_id']);
      case ('weekly_checkins', 'user_profiles'):
        return one('user_profiles', row['user_id']);
      case ('workout_programs', 'program_workouts') when inner == 'count':
        return [
          {
            'count': table('program_workouts')
                .where((w) => w['program_id'] == row['id'])
                .length
          }
        ];
      default:
        throw _Unsupported('embed $name on $t');
    }
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});

  // ── Turns ─────────────────────────────────────────────────────────────────

  /// Signs the singleton session in as [d]'s actor (if it is not already).
  /// Call it at the start of every step that actor takes. In a widget test,
  /// inside `tester.runAsync`.
  Future<void> signIn(String uid) async {
    if (Supabase.instance.client.auth.currentUser?.id == uid) return;
    await Supabase.instance.client.auth.recoverSession(_session(uid));
  }

  /// [d]'s turn: signed in as [d]'s actor, with whatever realtime would have
  /// delivered to [d] meanwhile delivered first (ticks, then notifications).
  /// Returns the notification rows newly delivered.
  Future<List<Row>> turn(Device d) async {
    await signIn(d.uid);
    d.deliverTicks();
    await settle();
    final arrived = d.deliverNotifications();
    await settle();
    return arrived;
  }
}

/// One table's columns ([CnBackend.schema]): each column mapped to its
/// default — a constant, [now] (now()), [today] (CURRENT_DATE, the
/// server's UTC date), [uuid] (gen_random_uuid(), answered here as the
/// fake's own `table-n` id), or [none] (no default: an INSERT must name it,
/// see [required]). `null` = nullable with no default.
class CnTable {
  const CnTable(this.columns, {required this.notNull});

  final Map<String, Object?> columns;

  /// Every NOT NULL column (with or without a default).
  final Set<String> notNull;

  static const none = _Default('none');
  static const now = _Default('now()');
  static const today = _Default('CURRENT_DATE');
  static const uuid = _Default('gen_random_uuid()');

  /// Columns an INSERT must name with a value: no default, and NOT NULL. (A
  /// column a BEFORE INSERT trigger requires is nullable here and refused by
  /// [CnBackend.insertTriggerRefusal] instead.)
  Iterable<String> get required => [
        for (final e in columns.entries)
          if (identical(e.value, none)) e.key
      ];
}

class _Default {
  const _Default(this.sql);
  final String sql;
}

class _Unsupported implements Exception {
  _Unsupported(this.what);
  final String what;
}

// ── Realtime ────────────────────────────────────────────────────────────────

/// The realtime server end of the socket the real RealtimeClient opens
/// (`RealtimeClientOptions.transport`). Answers joins, heartbeats and leaves,
/// and pushes each notification INSERT, as `postgres_changes`, to every
/// joined channel on `notifications` whose `recipient_id=eq.<id>` filter
/// matches it — the filter the server applies. The harness pattern of
/// test/widget/m23_p3_d11_watcher_remount_refresh_test.dart (copied: shared
/// support is not modified). Only notifications are pushed; every other
/// table's live delivery is [Device.deliverTicks].
class CnRealtime {
  _CnSocket? _socket;
  final joined = <String, List<Map<String, dynamic>>>{};

  /// Every `postgres_changes` push sent, as `(topic, recipient)`.
  final pushed = <(String, Object?)>[];

  WebSocketChannel connect(String url, Map<String, String> headers) {
    joined.clear();
    return _socket = _CnSocket(this);
  }

  void _receive(String raw) {
    final msg = jsonDecode(raw) as Map<String, dynamic>;
    final topic = msg['topic'] as String;
    final event = msg['event'] as String;
    Map<String, dynamic> response = {};
    if (event == 'phx_join') {
      final config = (msg['payload'] as Map)['config'] as Map;
      final filters = [
        for (final (i, f) in (config['postgres_changes'] as List).indexed)
          {...(f as Map<String, dynamic>), 'id': 100 + i},
      ];
      joined[topic] = filters;
      response = {'postgres_changes': filters};
    } else if (event == 'phx_leave') {
      joined.remove(topic);
    } else if (event != 'heartbeat') {
      return; // access_token and the like need no answer
    }
    _send({
      'topic': topic,
      'event': 'phx_reply',
      'payload': {'status': 'ok', 'response': response},
      'ref': msg['ref'],
    });
  }

  void _send(Map<String, dynamic> m) {
    final s = _socket;
    if (s != null && !s.toClient.isClosed) s.toClient.add(jsonEncode(m));
  }

  /// A notification row was inserted: push it where the server would.
  void inserted(Row record) {
    for (final e in joined.entries) {
      final ids = [
        for (final f in e.value)
          if (f['table'] == 'notifications' &&
              f['filter'] == 'recipient_id=eq.${record['recipient_id']}')
            f['id']
      ];
      if (ids.isEmpty) continue;
      pushed.add((e.key, record['recipient_id']));
      _send({
        'topic': e.key,
        'event': 'postgres_changes',
        'payload': {
          'ids': ids,
          'data': {
            'type': 'INSERT',
            'schema': 'public',
            'table': 'notifications',
            'commit_timestamp': record['created_at'],
            'columns': [
              for (final k in record.keys)
                {'name': k, 'type': record[k] is bool ? 'bool' : 'text'},
            ],
            'record': record,
            'errors': null,
          },
        },
        'ref': null,
      });
    }
  }
}

/// Only what the realtime client uses; anything else fails loudly.
class _CnSocket implements WebSocketChannel {
  _CnSocket(this.server);
  final CnRealtime server;
  final toClient = StreamController<String>();
  late final WebSocketSink _sink = _CnSink(this);

  @override
  Stream<dynamic> get stream => toClient.stream;
  @override
  WebSocketSink get sink => _sink;
  @override
  Future<void> get ready => Future.value();
  @override
  String? get protocol => null;
  @override
  int? get closeCode => null;
  @override
  String? get closeReason => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CnSink implements WebSocketSink {
  _CnSink(this.socket);
  final _CnSocket socket;

  @override
  void add(dynamic data) => socket.server._receive(data as String);
  @override
  Future<void> close([int? closeCode, String? closeReason]) =>
      socket.toClient.close();
  @override
  Future<void> get done => Completer<void>().future;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// SOURCE PIN — a last resort, used only where the app's own refresh is a
/// private closure inside a screen these journeys do not mount (each caller
/// says which). Asserts that in [file], within [window] characters after the
/// first [anchor] (the save call), [via] (by default a `refreshForAccount(`)
/// follows and, after it, an `.invalidate(P)` for every P in [invalidated].
/// The journey then applies the same invalidations itself, so what the
/// server says can be read; this pin is what fails if the app's refresh is
/// removed.
void expectAppRefresh(String file, String anchor, List<String> invalidated,
    {String via = 'refreshForAccount(', int window = 1800}) {
  final src = File(file).readAsStringSync();
  final at = src.indexOf(anchor);
  expect(at, isNot(-1), reason: '$file no longer contains `$anchor`');
  final tail = src.substring(at, (at + window).clamp(0, src.length));
  final refresh = tail.indexOf(via);
  expect(refresh, isNot(-1), reason: '$file: no `$via` after `$anchor`');
  for (final p in invalidated) {
    expect(tail.indexOf('.invalidate($p)', refresh), isNot(-1),
        reason: '$file: the refresh after `$anchor` no longer re-reads $p');
  }
}

/// Keeps a test clear of local midnight: when fewer than [margin] remain in
/// the local day, waits until just past it, so every "today" the app and the
/// test compute in one test is the same local date. (The app reads
/// `DateTime.now()` directly; it has no clock to fix.) Returns the local date
/// the test then runs on.
Future<DateTime> awayFromLocalMidnight(
    {Duration margin = const Duration(seconds: 20)}) async {
  var now = DateTime.now();
  final left = DateTime(now.year, now.month, now.day + 1).difference(now);
  if (left < margin) {
    await Future<void>.delayed(left + const Duration(milliseconds: 500));
    now = DateTime.now();
  }
  return DateTime(now.year, now.month, now.day);
}

/// Lets queued microtasks and zero-delay futures run (re-reads scheduled by an
/// invalidation, ticker events). No timers advance.
Future<void> settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

// ── A device: one actor's app ───────────────────────────────────────────────

User userFor(String uid) => User(
      id: uid,
      appMetadata: const {},
      userMetadata: const {},
      aud: 'authenticated',
      createdAt: '2026-01-01T00:00:00Z',
    );

class Device {
  Device(this.backend, this.uid, {List<Override> overrides = const []}) {
    container = ProviderContainer(overrides: [
      currentUserProvider.overrideWithValue(userFor(uid)),
      tableTickerProvider.overrideWith((ref, table) => _ticker(table).stream),
      ...overrides,
    ]);
    // What the watcher primes with: notifications already there are history.
    _seen.addAll([
      for (final n in backend.rows('notifications', {'recipient_id': uid}))
        n['id'] as String
    ]);
    _heard = backend.changes.length;
  }

  final CnBackend backend;
  final String uid;
  late final ProviderContainer container;
  final _tickers = <String, StreamController<int>>{};
  final _counts = <String, int>{};
  final _seen = <String>{};
  int _heard = 0;
  final _subs = <ProviderSubscription<Object?>>[];

  StreamController<int> _ticker(String table) =>
      _tickers.putIfAbsent(table, () => StreamController<int>()..add(0));

  /// A screen holding [p] open (keeps an autoDispose read alive and lets a
  /// ticker re-read it).
  void open(ProviderListenable<Object?> p) =>
      _subs.add(container.listen(p, (_, __) {}));

  Future<T> read<T>(ProviderListenable<Future<T>> p) => container.read(p);

  void deliverTicks() {
    final fresh = backend.changes.sublist(_heard).toSet();
    _heard = backend.changes.length;
    for (final t in fresh) {
      final c = _tickers[t];
      if (c == null) continue; // nothing on this device listens to it
      final n = (_counts[t] ?? 0) + 1;
      _counts[t] = n;
      c.add(n);
    }
  }

  List<Row> deliverNotifications() {
    final fresh = [
      for (final n in backend.rows('notifications', {'recipient_id': uid}))
        if (!_seen.contains(n['id'])) n
    ];
    for (final n in fresh) {
      _seen.add(n['id'] as String);
      refreshForNotification(n['type'] as String?, container.invalidate);
    }
    return fresh;
  }

  void dispose() {
    for (final s in _subs) {
      s.close();
    }
    container.dispose();
    for (final c in _tickers.values) {
      unawaited(c.close());
    }
  }
}

// ── Sessions ─────────────────────────────────────────────────────────────────

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

int get _exp =>
    DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
    1000;

/// A bearer token for [uid] (read, never verified, by [CnBackend.who]).
String jwtFor(String uid) => [
      _b64({'alg': 'HS256', 'typ': 'JWT'}),
      _b64({'sub': uid, 'role': 'authenticated', 'exp': _exp, 'aud': 'authenticated'}),
      'not-verified-client-side',
    ].join('.');

/// [uid]'s own app on another phone, for the one test that keeps the
/// singleton session on the other actor: the same backend, as [uid], without
/// signing the singleton in. Dispose it at the end.
SupabaseClient otherPhone(CnBackend backend, String uid) => SupabaseClient(
      'http://127.0.0.1:1',
      'test-publishable-key',
      httpClient: backend,
      accessToken: () async => jwtFor(uid),
    );

String _session(String uid) {
  final exp = _exp;
  final jwt = jwtFor(uid);
  return jsonEncode({
    'access_token': jwt,
    'token_type': 'bearer',
    'expires_in': 315360000,
    'expires_at': exp,
    'refresh_token': 'test-refresh-$uid',
    'user': {
      'id': uid,
      'app_metadata': {},
      'user_metadata': {},
      'aud': 'authenticated',
      'created_at': '2026-01-01T00:00:00Z',
    },
  });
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

/// Unroutable URL: nothing can reach a real service.
Future<void> initCnSupabase(CnBackend backend) => Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: backend,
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
