import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/observability/app_failure.dart';
import '../../../core/utils/read_all_rows.dart';
import 'coach_triage.dart';
import 'still_reading.dart';
import '../../auth/domain/auth_provider.dart';

/// FIT-032 · assembling `ClientSignals` from the sources a coach may read.
///
/// `coach_triage.dart` holds the rules and explains which sources are
/// authorized and why `workout_logs` is not one of them. This file is only the
/// reads.
///
/// ── TWO DISCIPLINES THIS FILE IS HELD TO ───────────────────────────────────
/// **Errors propagate.** Not one `catch { return []; }`. F-15 is the record of
/// what that costs on this exact screen: a failed read reached the coach as
/// "no clients", "no check-ins", "no workouts" — their whole roster, gone. A
/// throw here becomes an `AsyncError` the surface can state.
///
/// **No `workout_logs`.** SEC-G3 forbids it and `QA_EVIDENCE §3ah` explains
/// why: RLS denies a coach's read and PostgREST answers `200` with `[]`, so an
/// `At risk` row built on it would fire for every client, always.
///
/// **Each client's newest row, however busy the others are.** M22 · C-08: the
/// "newest per client" reads below asked for every client's rows in one
/// request, newest first. PostgREST answers at most `max_rows` (1000) and
/// says nothing about the rest, so busy clients' newer rows pushed the
/// quietest clients' last session, unreviewed check-in and question off the
/// end: never "At risk", never "Review", never "Reply" — the clients this card
/// exists for. They page now (`readFirstPerKey`) until every client is seen.
///
/// ── AND ONE THING IT CANNOT PROVE ──────────────────────────────────────────
/// The `Assign` signal reads `workout_program_assignments`, one of SEC-G2's
/// four two-party tables. The rows can be read; their **authenticity** is what
/// F-21/OD-14 leaves open. Same standing as `/workout-detail`: the surface may
/// be built, and it must not claim the assignment behind it is genuine.
final _db = Supabase.instance.client;

/// [coachId]'s active client ids.
Future<List<String>> _activeClientIds(String coachId) async {
  final rels = await _db
      .from('coach_client_relationships')
      .select('client_id')
      .eq('coach_id', coachId)
      .eq('status', 'active');
  return (rels as List).map((r) => r['client_id'] as String).toList();
}

int? _wholeDaysSince(String? iso) {
  if (iso == null) return null;
  final at = DateTime.tryParse(iso);
  if (at == null) return null;
  return _calendarDays(at.toLocal(), DateTime.now());
}

/// Calendar days from [a]'s date to [b]'s. M18 · CL-6: on UTC dates, as
/// program_schedule.dart counts: two local midnights are 23 h apart across a
/// spring DST change, which `inDays` reads as 0.
int _calendarDays(DateTime a, DateTime b) =>
    DateTime.utc(b.year, b.month, b.day)
        .difference(DateTime.utc(a.year, a.month, a.day))
        .inDays;

const _weekdays = [
  'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday',
];

/// Trims a client's own words to something that fits one row without changing
/// them. Cut at a word boundary, with an ellipsis, never mid-word.
String? excerpt(String? text, {int max = 48}) {
  final t = text?.trim();
  if (t == null || t.isEmpty) return null;
  final flat = t.replaceAll(RegExp(r'\s+'), ' ');
  if (flat.length <= max) return flat;
  final cut = flat.substring(0, max);
  final space = cut.lastIndexOf(' ');
  return '${(space > max ~/ 2 ? cut.substring(0, space) : cut).trimRight()}…';
}

/// Auto-disposed so that each visit to the dashboard reads it again. Kept for
/// the session, it was read once and never again: nothing invalidates it (the
/// dashboard's refreshes name the other providers), so a client the coach had
/// just reviewed, answered or assigned kept their "Review", "Reply" or
/// "Assign" row, and a new client never appeared, until the app restarted.
/// Every row leaves the dashboard (`context.go`), so coming back is a new visit.
final coachTriageSignalsProvider =
    FutureProvider.autoDispose<List<ClientSignals>>((ref) async {
  // QAX-SES-01: recompute for whoever is signed in now, not whoever was.
  ref.watch(currentUserProvider.select((u) => u?.id));
  // P0-FL-62c: the rows (and a failure) are marked as the coach's whose token
  // asked — the auth client's id as the read starts, which a provider that has
  // not heard of a switch yet would get wrong. Riverpod keeps them through the
  // next coach's read and its failure; the card draws them for their own
  // coach only. Every later step asks [stillMine] first: a step sent after a
  // switch would go out under the next coach's token with this coach's client
  // ids.
  final coachId = _db.auth.currentUser?.id;
  try {
    return await ownedRead(coachId, () => _triageFor(coachId));
  } catch (e, st) {
    reportError('coachTriageSignalsProvider', e, st);
    rethrow;
  }
});

/// The coach this read started for has left: nothing more is asked as them.
void _stillMine(String coachId) {
  if (accountLeft(coachId)) {
    throw StateError('coach triage read: the signed-in account changed');
  }
}

Future<List<ClientSignals>> _triageFor(String? coachId) async {
  if (coachId == null) return const [];

  final ids = await _activeClientIds(coachId);
  _stillMine(coachId);
  // No clients is a real answer and stays distinguishable from a failed read.
  if (ids.isEmpty) return const [];

  final names = <String, String>{};
  for (final p in (await _db
          .from('user_profiles')
          .select('id, first_name, last_name')
          .inFilter('id', ids)) as List) {
    final n = '${p['first_name'] ?? ''} ${p['last_name'] ?? ''}'.trim();
    if (n.isNotEmpty) names[p['id'] as String] = n;
  }
  _stillMine(coachId);

  // ── Review · weekly_checkins (114: owner or is_active_coach_of) ──────────
  final week = <String, int>{};
  final note = <String, String?>{};
  // Newest first, so the first one seen per client is the one to show.
  final checkins = await readFirstPerKey(
    () => _db
        .from('weekly_checkins')
        .select('id, user_id, week_number, notes, submitted_at, reviewed_at')
        .inFilter('user_id', ids)
        .not('submitted_at', 'is', null)
        .isFilter('reviewed_at', null)
        .order('submitted_at', ascending: false)
        .order('id', ascending: true),
    keyOf: (c) => c['user_id'] as String?,
    wanted: ids.toSet(),
    beforeNextPage: () => _stillMine(coachId),
  );
  _stillMine(coachId);
  for (final MapEntry(key: uid, value: c) in checkins.entries) {
    week[uid] = (c['week_number'] as num?)?.toInt() ?? 0;
    note[uid] = excerpt(c['notes'] as String?);
  }

  // ── At risk · workout_sessions (100: owner or is_active_coach_of) ────────
  final lastSession = <String, int>{};
  final sessions = await readFirstPerKey(
    () => _db
        .from('workout_sessions')
        .select('id, user_id, started_at')
        .inFilter('user_id', ids)
        .eq('status', 'completed')
        .order('started_at', ascending: false)
        .order('id', ascending: true),
    keyOf: (s) => s['user_id'] as String?,
    wanted: ids.toSet(),
    beforeNextPage: () => _stillMine(coachId),
  );
  _stillMine(coachId);
  for (final MapEntry(key: uid, value: s) in sessions.entries) {
    final d = _wholeDaysSince(s['started_at'] as String?);
    if (d != null) lastSession[uid] = d;
  }

  // ── Reply · the coach's own threads (participant-scoped) ─────────────────
  final asked = <String, String?>{};
  final convos = await _db
      .from('conversations')
      .select('id, participant_1, participant_2')
      .or('participant_1.eq.$coachId,participant_2.eq.$coachId');
  _stillMine(coachId);
  final otherParty = <String, String>{};
  for (final c in convos as List) {
    final p1 = c['participant_1'] as String?;
    final p2 = c['participant_2'] as String?;
    final other = p1 == coachId ? p2 : p1;
    if (other != null && ids.contains(other)) {
      otherParty[c['id'] as String] = other;
    }
  }
  if (otherParty.isNotEmpty) {
    final questions = await readFirstPerKey(
      () => _db
          .from('messages')
          .select('id, conversation_id, sender_id, content, is_read, sent_at')
          .inFilter('conversation_id', otherParty.keys.toList())
          .eq('is_read', false)
          .order('sent_at', ascending: false)
          .order('id', ascending: true),
      keyOf: (m) {
        final uid = otherParty[m['conversation_id'] as String?];
        // Only the CLIENT's unread messages are a reason to reply. The coach's
        // own unread-by-the-client messages are not.
        return uid != null && m['sender_id'] == uid ? uid : null;
      },
      wanted: otherParty.values.toSet(),
      beforeNextPage: () => _stillMine(coachId),
    );
    _stillMine(coachId);
    for (final MapEntry(key: uid, value: m) in questions.entries) {
      asked[uid] = excerpt(m['content'] as String?);
    }
  }

  // ── Assign · assignments + the programme's own duration ──────────────────
  // BLOCKED-BY-F21 for integrity claims. See the file header.
  final until = <String, int>{};
  final endsOn = <String, String>{};
  final hasNext = <String>{};
  final assignments = await _db
      .from('workout_program_assignments')
      .select('client_id, program_id, start_date, status')
      .inFilter('client_id', ids)
      .eq('status', 'active');
  _stillMine(coachId);
  final programIds = (assignments as List)
      .map((a) => a['program_id'])
      .whereType<String>()
      .toSet()
      .toList();
  final durations = <String, int>{};
  if (programIds.isNotEmpty) {
    for (final p in (await _db
            .from('workout_programs')
            .select('id, plan, duration_weeks')
            .inFilter('id', programIds)) as List) {
      // The engine's plan states its length; a Program Builder program has no
      // plan (093 fills it only for generated ones) and states it in the
      // `duration_weeks` column, which the client's own page already counts
      // weeks from. Reading only the plan meant "Block ends · needs next" never
      // fired for any program a coach built by hand.
      int? asWeeks(Object? v) => v is num ? v.toInt() : int.tryParse('$v');
      final n = asWeeks((p['plan'] as Map?)?['duration_weeks']) ??
          asWeeks(p['duration_weeks']);
      if (n != null && n > 0) durations[p['id'] as String] = n;
    }
    _stillMine(coachId);
  }
  for (final a in assignments) {
    final uid = a['client_id'] as String?;
    final pid = a['program_id'] as String?;
    if (uid == null || pid == null) continue;
    final weeks = durations[pid];
    final start = DateTime.tryParse('${a['start_date']}');
    // No duration means no end date. The row is not produced rather than
    // guessed — a coach told to assign a block that has not ended is noise.
    if (weeks == null || start == null) continue;
    // M18 · CL-6: the last day is the Sunday of week N, week 1 being the
    // Monday-to-Sunday week containing start_date (program_schedule.dart; R2's
    // "Program complete" follows it). `start + N × 7 days` named a Wednesday
    // start's block as ending on a Wednesday, 3 days late, and any block a
    // day late.
    final end = DateTime(
        start.year, start.month, start.day - (start.weekday - 1) + weeks * 7 - 1);
    final days = _calendarDays(DateTime.now(), end);
    // More than one active assignment for a client means a successor exists.
    if (until.containsKey(uid)) {
      hasNext.add(uid);
      if (days <= until[uid]!) continue;
    }
    until[uid] = days;
    endsOn[uid] = _weekdays[end.weekday - 1];
  }

  // ── At risk · the AI drop-off score ──────────────────────────────────────
  // `ClientSignals.churnRisk` and its threshold (`churnRiskThreshold`, the 50
  // the dashboard's AI panel already uses) were defined but never fed, so a
  // client the coaching engine rated likely to drop off never reached "Needs you
  // today" unless they had also gone silent. Same RPC as the AI panel; errors
  // propagate like every other read here.
  final churn = <String, int>{};
  for (final r in (await _db.rpc('coach_client_ai_signals')) as List) {
    final uid = r['client_id'] as String?;
    final c = r['churn_risk'];
    if (uid != null && c is num) churn[uid] = c.round();
  }
  _stillMine(coachId);

  return [
    for (final id in ids)
      ClientSignals(
        clientId: id,
        clientName: names[id],
        unrepliedCheckinWeek: week[id],
        unrepliedCheckinNote: note[id],
        daysSinceLastSession: lastSession[id],
        daysUntilBlockEnds: until[id],
        blockEndsOn: endsOn[id],
        hasNextBlock: hasNext.contains(id),
        unansweredMessage: asked[id],
        churnRisk: churn[id],
      ),
  ];
}
