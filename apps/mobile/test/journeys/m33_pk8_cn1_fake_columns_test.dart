// M33 PK-8 · the CN-1 fake backend checks columns (survey D15; cn1_qa_r3
// note 3, carried in r4).
//
// Before PK-8 the fake (m32_cn1_backend.dart) stored whatever keys a write
// sent, so a journey could "save" a column QA does not have, or "save" a row
// without a column QA requires, and pass. These tests send such writes as an
// actor through the real supabase client ([otherPhone]) and require the fake
// to refuse them as PostgREST / Postgres do, writing nothing:
//   * a column the table does not have → 400 PGRST204 (PostgREST's "Could
//     not find the '<col>' column of '<table>' in the schema cache");
//   * an INSERT that omits (or nulls) a NOT NULL column with no default, or
//     an UPDATE that nulls a NOT NULL column → 400 23502 (not_null_violation).
// Each refusal has a control: the same write, corrected, passes.
//
// The expectations below are written out here, independently of the fake's
// own table (CnBackend.schema), from the migrations (QA's shape, through
// 192 — the fake's stated frontier):
//   coach_client_relationships  000:113-123 (coach_id, client_id NOT NULL)
//   notifications               004:7-16    (title NOT NULL, no default)
//   workout_programs            001:69-79   (name)
//   program_workouts            001:81-91   (week_number, day_of_week, title)
//   workout_program_assignments 001:93-102  (none)
//   workout_sessions            001:145-156 (workout_title)
//   workout_set_logs            001:158-169 (exercise_name, set_number)
// and, not a NOT NULL column but a BEFORE INSERT trigger (M34 · EC · QA-B #2):
//   workout_set_logs.set_id     120:84-101 trg_workout_set_logs_require_identity
//                               refuses NULL or btrim(set_id) = '' with
//                               RAISE EXCEPTION → 400 P0001 (not 23502)
//   weekly_checkins             000:146-162 (user_id, week_number,
//                               week_start_date)
// No app code is under test here.

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'm32_cn1_backend.dart';

late CnBackend backend;
final _phones = <SupabaseClient>[];

SupabaseClient _as(String uid) {
  final p = otherPhone(backend, uid);
  _phones.add(p);
  return p;
}

Matcher _refused(String code) =>
    throwsA(isA<PostgrestException>().having((e) => e.code, 'code', code));

/// One valid write per table the CN-1 journeys write, in dependency order,
/// each as an actor its insert policy admits.
final _valid = <(String table, String who, Map<String, Object?> row)>[
  ('coach_client_relationships', clientC, {
    'client_id': clientC, 'coach_id': coachA,
    'status': 'pending', 'initiated_by': 'client',
  }),
  ('notifications', clientC, {'recipient_id': clientC, 'title': 't'}),
  ('workout_programs', coachA, {'id': 'p1', 'coach_id': coachA, 'name': 'P'}),
  ('program_workouts', coachA, {
    'program_id': 'p1', 'week_number': 1, 'day_of_week': 'monday',
    'title': 'Day 1',
  }),
  ('workout_program_assignments', coachA, {
    'program_id': 'p1', 'client_id': clientC, 'coach_id': coachA,
  }),
  ('workout_sessions', clientC, {
    'id': 's1', 'user_id': clientC, 'workout_title': 'Day 1',
  }),
  ('workout_set_logs', clientC, {
    'session_id': 's1', 'user_id': clientC, 'exercise_name': 'Squat',
    'set_number': 1, 'set_id': 'squat:s1',
  }),
  ('weekly_checkins', clientC, {
    'user_id': clientC, 'week_number': 1, 'week_start_date': '2026-12-21',
  }),
];

/// NOT NULL without a default, per the migrations cited in the header.
/// (workout_set_logs.set_id is required by a trigger instead: P0001, below.)
const _required = <String, List<String>>{
  'coach_client_relationships': ['coach_id', 'client_id'],
  'notifications': ['title'],
  'workout_programs': ['name'],
  'program_workouts': ['week_number', 'day_of_week', 'title'],
  'workout_program_assignments': [],
  'workout_sessions': ['workout_title'],
  'workout_set_logs': ['exercise_name', 'set_number'],
  'weekly_checkins': ['user_id', 'week_number', 'week_start_date'],
};

/// Required columns the insert policy itself reads (113:271-285; 100/114:
/// user_id = auth.uid()).
const _policyReads = <String, List<String>>{
  'coach_client_relationships': ['coach_id', 'client_id'],
  'weekly_checkins': ['user_id'],
};

/// Tables with no created_at column (001:81-102, 001:145-169): the fake must
/// not invent one, or a read ordering by it would pass here and fail on QA.
const _noCreatedAt = [
  'program_workouts', 'workout_program_assignments',
  'workout_sessions', 'workout_set_logs',
];

Future<void> _insertAll() async {
  for (final (t, who, row) in _valid) {
    await _as(who).from(t).insert(row);
  }
}

void main() {
  setUp(() {
    backend = CnBackend()
      ..seedProfile(coachA, first: 'Avery', last: 'Stone', role: 'coach')
      ..seedProfile(clientC, first: 'Cara', last: 'Lane', role: 'client');
  });

  tearDown(() async {
    for (final p in _phones) {
      await p.dispose();
    }
    _phones.clear();
    expect(backend.unsupported, isEmpty);
  });

  test('INSERT naming a column the table does not have: PGRST204, nothing '
      'written; the same row without it passes', () async {
    for (final (t, who, row) in _valid) {
      final before = backend.rows(t).length;
      await expectLater(
          _as(who).from(t).insert({...row, 'not_a_column': 1}),
          _refused('PGRST204'),
          reason: t);
      expect(backend.rows(t), hasLength(before), reason: '$t: nothing written');
      // Control: the correct row passes.
      await _as(who).from(t).insert(row);
      expect(backend.rows(t), hasLength(before + 1), reason: '$t: control');
    }
  });

  // M34 · EC · QA-B #3: renamed. It said "workout_name vs workout_title",
  // but workout_name IS a column (005:71) and the write sends `title`.
  test('a plausible misspelling is refused too (title, not a column of '
      'workout_sessions, beside workout_title; energy and energy_level on '
      'weekly_checkins are both real)', () async {
    await expectLater(
        _as(clientC).from('workout_sessions').insert(
            {'user_id': clientC, 'workout_title': 'W', 'title': 'W'}),
        _refused('PGRST204'));
    // weekly_checkins really has both energy (000:153) and energy_level
    // (001:34): both pass.
    await _as(clientC).from('weekly_checkins').insert({
      'user_id': clientC, 'week_number': 1, 'week_start_date': '2026-12-21',
      'energy': 3, 'energy_level': 3,
    });
  });

  test('INSERT omitting, or nulling, a NOT NULL column with no default: '
      '23502, nothing written', () async {
    for (final (t, who, row) in _valid) {
      for (final col in _required[t]!) {
        final before = backend.rows(t).length;
        final omitted = {...row}..remove(col);
        // Postgres runs the RLS WITH CHECK before the NOT NULL check
        // (ExecInsert), so a column the policy itself reads is refused by
        // the policy first.
        final code = (_policyReads[t] ?? const []).contains(col)
            ? '42501'
            : '23502';
        await expectLater(_as(who).from(t).insert(omitted), _refused(code),
            reason: '$t without $col');
        await expectLater(
            _as(who).from(t).insert({...row, col: null}), _refused(code),
            reason: '$t with $col = null');
        expect(backend.rows(t), hasLength(before), reason: '$t: nothing written');
      }
      // Control: the complete row passes.
      await _as(who).from(t).insert(row);
    }
  });

  test(
      'workout_set_logs INSERT with set_id omitted, null, empty or all '
      'spaces: P0001 naming set_id (the require-identity trigger, not '
      'NOT NULL), nothing written; a real set_id passes', () async {
    await _as(clientC)
        .from('workout_sessions')
        .insert({'id': 's1', 'user_id': clientC, 'workout_title': 'Day 1'});
    final row = <String, Object?>{
      'session_id': 's1', 'user_id': clientC, 'exercise_name': 'Squat',
      'set_number': 1,
    };
    final raised = throwsA(isA<PostgrestException>()
        .having((e) => e.code, 'code', 'P0001')
        .having((e) => e.message, 'message',
            contains('workout_set_logs.set_id is required')));
    final blanks = <String, Map<String, Object?>>{
      'omitted': row,
      'null': {...row, 'set_id': null},
      'empty': {...row, 'set_id': ''},
      'spaces': {...row, 'set_id': '   '},
    };
    for (final MapEntry(key: what, value: r) in blanks.entries) {
      await expectLater(
          _as(clientC).from('workout_set_logs').insert(r), raised,
          reason: 'set_id $what');
    }
    // The trigger fires BEFORE the insert policy (ExecInsert): a row the
    // policy would refuse (coachA writing clientC's set) is still P0001.
    await expectLater(
        _as(coachA).from('workout_set_logs').insert({...row, 'set_id': ' '}),
        raised,
        reason: 'trigger before policy');
    expect(backend.rows('workout_set_logs'), isEmpty,
        reason: 'nothing written');

    // Control: a real set_id passes.
    await _as(clientC)
        .from('workout_set_logs')
        .insert({...row, 'id': 'l1', 'set_id': 'squat:s1'});
    expect(backend.rows('workout_set_logs').single['set_id'], 'squat:s1');
    // ... and the policy still refuses coachA's identified row (42501).
    await expectLater(
        _as(coachA).from('workout_set_logs').insert({...row, 'set_id': 'x:s1'}),
        _refused('42501'));

    // The trigger fires on an upsert's proposed row too, conflict or not.
    await expectLater(
        _as(clientC).from('workout_set_logs').upsert(
            {...row, 'id': 'l1', 'set_id': '  ', 'reps': 9},
            onConflict: 'id'),
        raised,
        reason: 'ON CONFLICT path');
    expect(backend.rows('workout_set_logs').single['reps'], isNull,
        reason: 'nothing changed');

    // btrim(text) strips spaces only: a tab is not blank to the trigger.
    await _as(clientC)
        .from('workout_set_logs')
        .insert({...row, 'set_number': 2, 'set_id': '\t'});
    expect(backend.rows('workout_set_logs'), hasLength(2));

    // A server-side insert (a seed) without one is a test bug and throws.
    expect(() => backend.serverInsert('workout_set_logs', {...row, 'set_id': ''}),
        throwsStateError);
    expect(backend.rows('workout_set_logs'), hasLength(2));
  });

  test('a NOT NULL column WITH a default may be omitted (status, '
      'initiated_by, read, type, body, completed, started_at)', () async {
    await _as(clientC).from('coach_client_relationships').insert({
      'client_id': clientC, 'coach_id': coachA,
    });
    await _as(clientC)
        .from('notifications')
        .insert({'recipient_id': clientC, 'title': 't'});
    final n = backend.rows('notifications').single;
    expect((n['read'], n['type'], n['body']), (false, 'general', ''));
    await _as(clientC).from('workout_sessions').insert(
        {'id': 's9', 'user_id': clientC, 'workout_title': 'W'});
    await _as(clientC).from('workout_set_logs').insert({
      'session_id': 's9', 'user_id': clientC, 'exercise_name': 'Squat',
      'set_number': 1, 'set_id': 'squat:s1',
    });
    expect(backend.rows('workout_set_logs').single['completed'], true);
  });

  test('UPDATE naming a column the table does not have: PGRST204, nothing '
      'changed; a real column passes', () async {
    await _insertAll();
    await expectLater(
        _as(clientC)
            .from('workout_sessions')
            .update({'status': 'completed', 'finished_at': 'x'})
            .eq('id', 's1'),
        _refused('PGRST204'));
    expect(backend.rows('workout_sessions').single['status'], 'in_progress',
        reason: 'the whole statement is refused');
    await expectLater(
        _as(clientC)
            .from('coach_client_relationships')
            .update({'cancellation_reason': 'x'})
            .eq('client_id', clientC),
        _refused('PGRST204'));
    // Refused even when no row matches (PostgREST checks the payload first).
    await expectLater(
        _as(clientC)
            .from('weekly_checkins')
            .update({'mood_score': 3})
            .eq('id', 'nobody'),
        _refused('PGRST204'));
    // Control.
    await _as(clientC)
        .from('workout_sessions')
        .update({'status': 'completed', 'completed_at': backend.now()})
        .eq('id', 's1');
    expect(backend.rows('workout_sessions').single['status'], 'completed');
  });

  test('UPDATE setting a NOT NULL column to null: 23502, nothing changed',
      () async {
    await _insertAll();
    await expectLater(
        _as(clientC)
            .from('weekly_checkins')
            .update({'week_start_date': null, 'mood': 2})
            .eq('user_id', clientC),
        _refused('23502'));
    // status is NOT NULL WITH a default (000:117): null is still refused.
    await expectLater(
        _as(clientC)
            .from('coach_client_relationships')
            .update({'status': null})
            .eq('client_id', clientC),
        _refused('23502'));
    final w = backend.rows('weekly_checkins').single;
    expect((w['week_start_date'], w['mood']), ('2026-12-21', null));
    expect(backend.rows('coach_client_relationships').single['status'],
        'pending');
    // Control: a nullable column may be nulled.
    await _as(clientC)
        .from('weekly_checkins')
        .update({'notes': null, 'mood': 2})
        .eq('user_id', clientC);
    expect(backend.rows('weekly_checkins').single['mood'], 2);
  });

  test('UPSERT (merge-duplicates) onto an existing row naming an unknown '
      'column: PGRST204, nothing changed', () async {
    await _insertAll();
    final id = backend.rows('weekly_checkins').single['id'];
    await expectLater(
        _as(clientC).from('weekly_checkins').upsert({
          'id': id, 'user_id': clientC, 'week_number': 1,
          'week_start_date': '2026-12-21', 'mood': 4, 'sleep_quality': 2,
        }, onConflict: 'user_id,week_start_date'),
        _refused('PGRST204'));
    expect(backend.rows('weekly_checkins').single['mood'], isNull);
    // Control.
    await _as(clientC).from('weekly_checkins').upsert({
      'id': id, 'user_id': clientC, 'week_number': 1,
      'week_start_date': '2026-12-21', 'mood': 4,
    }, onConflict: 'user_id,week_start_date');
    expect(backend.rows('weekly_checkins').single['mood'], 4);
  });

  test('the fake invents no column: every stored row (trigger rows '
      'included) names only real columns', () async {
    await _insertAll();
    // A check-in that names a coach fires trg_notify_coach_on_checkin.
    await _as(clientC).from('weekly_checkins').insert({
      'user_id': clientC, 'week_number': 2, 'week_start_date': '2026-12-28',
      'coach_id': coachA,
    });
    expect(backend.rows('notifications', {'recipient_id': coachA}),
        hasLength(1));
    for (final t in _noCreatedAt) {
      expect(backend.rows(t).single.containsKey('created_at'), isFalse,
          reason: '$t has no created_at column (001)');
    }
    expect(backend.rows('workout_program_assignments').single['assigned_at'],
        isNotNull);
    expect(backend.rows('workout_sessions').single['started_at'], isNotNull);
  });

  test('a server-side insert (seed or trigger) naming an unknown column is '
      'a test bug and throws', () {
    expect(
        () => backend.serverInsert('notifications', {
              'recipient_id': clientC, 'title': 't', 'message': 'x',
            }),
        throwsStateError);
    expect(() => backend.serverInsert('notifications', {'recipient_id': clientC}),
        throwsStateError, reason: 'title is NOT NULL');
    expect(backend.rows('notifications'), isEmpty);
    // Control.
    backend.serverInsert('notifications', {'recipient_id': clientC, 'title': 't'});
    expect(backend.rows('notifications'), hasLength(1));
  });
}
