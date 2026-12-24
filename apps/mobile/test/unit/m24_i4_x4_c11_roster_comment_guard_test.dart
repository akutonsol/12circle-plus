import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Mission 24 · Item 4 · X4 · C-11 (optional): pins the corrected security
// comment on the coach roster read (coach_dashboard_screen.dart, above
// `workout_sessions`), and the migration facts it cites.
//
// M21 · C-11: the comment said `113:223` revoked `authenticated` from
// coach_client_relationships entirely, so the relationship row behind
// `is_active_coach_of` could not be forged. 113 revokes and then re-grants
// column-level SELECT, INSERT and UPDATE in the same file, and the hole it
// leaves (a coach re-activating a relationship the client ended) is closed
// only by 203, which is pending on QA. M23 corrected the comment;
// declared_denied_read_guard_test (M24 · C-11r) says the same. Nothing pinned
// the lib comment, so the false claim could come back unnoticed.
//
// This test:
//  1. pins the corrected statements in the comment (whitespace and `///`
//     ignored, so a reflow passes);
//  2. checks that what the comment cites is true of the sources it names:
//     113's lines (:175, :222-223, :232-246, :271, :292), no DELETE re-grant,
//     and 203's trigger;
//  3. refuses the old claim standing alone;
//  4. (M25 · X4-R1) checks what the comment says of 203 on QA against
//     supabase/expected_applied.json, as that file declares it, instead of
//     pinning QA's frontier: 203 must be in exactly one state there
//     (applied, excluded or pending; undeclared fails). While it is pending
//     the comment must say "NOT applied to QA" and "lists 203 as pending";
//     once it is applied it must say neither (the comment is then false and
//     must be rewritten). Any "QA is at N" in the comment must be the
//     declared frontier. It used to pin "192", so a migration-apply PR that
//     moved QA to 193 turned this red while 203 was still pending.
// Modelled on declared_denied_read_guard_test (a source-text guard of a
// security premise). HOW TO SEE IT FAIL: coach_dashboard_screen.dart from
// cplus-run/mission23/p3_impl/CO/before/ (logs/C-11_before.log); for 4, the
// declared state can be read from a copy:
// `--dart-define=C11_EXPECTED_APPLIED=<path>` (mission25/impl/W3, X4-R1).

const _screen =
    'lib/features/dashboard/presentation/coach_dashboard_screen.dart';
const _m113 =
    '../../supabase/migrations/113_rls_coach_client_relationships.sql';
const _m203 =
    '../../supabase/migrations/203_relationship_status_transitions.sql';

/// Read-only. A run may point it at a copy of the file (see the header).
const _expected = String.fromEnvironment('C11_EXPECTED_APPLIED',
    defaultValue: '../../supabase/expected_applied.json');

/// The `///` doc comments of [source], joined, whitespace collapsed.
String _docText(String source) => [
      for (final l in const LineSplitter().convert(source))
        if (l.trimLeft().startsWith('///')) l.trimLeft().substring(3),
    ].join(' ').replaceAll(RegExp(r'\s+'), ' ');

void main() {
  final doc = _docText(File(_screen).readAsStringSync());

  test(
      'C-11 · the roster comment states what 113 really does, and that 203 '
      'closes the hole', () {
    for (final fact in const [
      // 113 revokes, then re-grants column-level privileges.
      '113 revokes everything at :222-223, then re-grants `authenticated` '
          'column-level SELECT, INSERT and UPDATE on every column except '
          '`invite_token` / `invite_id` (:232-246). DELETE is not re-granted.',
      // What then guards the row: the policies and the integrity trigger.
      "113's insert policy (:271)",
      'Its update policy (:292)',
      '`trg_relationship_integrity` (:175)',
      // The hole that remains, and what closes it, and that it is pending.
      'a coach the client ended can restore the relationship',
      '203 (`trg_relationship_transitions`) closes that.',
      // Whether it is applied to QA is test 4's, against the declared state.
      'It is authored and locally verified',
    ]) {
      expect(doc, contains(fact),
          reason: 'coach_dashboard_screen.dart: the corrected C-11 statement '
              'is gone or changed: "$fact"');
    }
  });

  test('C-11 · the old claim is never made on its own', () {
    // The history note quotes the old claim only to correct it, in one
    // sentence with "113 re-grants it in the same file".
    final old = RegExp(r'`113:223` revoke[sd]? `authenticated`');
    final hits = old.allMatches(doc).toList();
    for (final h in hits) {
      final sentence =
          doc.substring(h.start, (h.end + 200).clamp(0, doc.length));
      expect(sentence, contains('113 re-grants it in the same file'),
          reason: 'the corrected-false claim (113 revoked `authenticated` '
              'entirely) is back without its correction');
    }
    expect(doc, isNot(contains('so the row cannot be forged')),
        reason: 'the false guarantee, stated as present fact');
  });

  test('C-11 · what the comment cites is true of 113 and 203', () {
    final m113 = const LineSplitter().convert(File(_m113).readAsStringSync());
    String line(int n) => m113[n - 1];
    expect(line(175), contains('CREATE TRIGGER trg_relationship_integrity'));
    expect(line(222),
        'REVOKE ALL ON public.coach_client_relationships FROM PUBLIC, anon;');
    expect(line(223),
        'REVOKE ALL ON public.coach_client_relationships FROM authenticated;');
    final grants = m113.sublist(231, 246).join('\n');
    for (final verb in const ['SELECT', 'INSERT', 'UPDATE']) {
      expect(
          grants,
          contains('GRANT $verb (%s) ON public.coach_client_relationships '
              'TO authenticated'),
          reason: '113 :232-246 re-grants column-level $verb');
    }
    expect(grants, contains("NOT IN ('invite_token', 'invite_id')"));
    expect(m113.where((l) => RegExp(r'GRANT\s+(ALL|DELETE)\b').hasMatch(l)),
        isEmpty,
        reason: 'DELETE is not re-granted');
    expect(line(271), contains('CREATE POLICY "relationship parties create"'));
    expect(line(292), contains('CREATE POLICY "relationship parties update"'));

    expect(File(_m203).readAsStringSync(),
        contains('trg_relationship_transitions'));
  });

  test(
      'C-11 · what the comment says of 203 on QA is what '
      'expected_applied.json declares', () {
    final qa = (jsonDecode(File(_expected).readAsStringSync())
        as Map)['environments']['qa'] as Map;
    final through = int.parse('${qa['applied_through']}');
    final pending = (qa['pending'] as Map?) ?? const {};
    final excluded = (qa['excluded'] as Map?) ?? const {};
    // The file's own rules: `pending` is above the frontier, `excluded` at or
    // below it, and every authored version is in exactly one state.
    final states = [
      if (pending.containsKey('203')) 'pending',
      if (excluded.containsKey('203') && through >= 203) 'excluded',
      if (through >= 203 && !excluded.containsKey('203')) 'applied',
    ];
    expect(states, hasLength(1),
        reason: 'expected_applied.json must declare 203 in exactly one '
            'state (applied_through $through): found $states');
    const notApplied = 'NOT applied to QA';
    const listedPending = '`supabase/expected_applied.json` lists 203 as '
        'pending';
    switch (states.single) {
      case 'pending':
        expect(doc, contains(notApplied),
            reason: '203 is pending on QA: the comment must say so');
        expect(doc, contains(listedPending),
            reason: '203 is pending on QA: the comment must say so');
      case 'excluded':
        expect(doc, contains(notApplied),
            reason: '203 is excluded on QA: it is not applied');
        expect(doc, isNot(contains(listedPending)),
            reason: '203 is excluded on QA, not pending');
      case 'applied':
        expect(doc, isNot(contains(notApplied)),
            reason: '203 is now applied to QA: the comment is false and must '
                'be rewritten');
        expect(doc, isNot(contains(listedPending)),
            reason: '203 is now applied to QA: the comment is false and must '
                'be rewritten');
    }
    // A frontier, if the comment states one, is the declared one.
    for (final m in RegExp(r'QA is at (\d+)').allMatches(doc)) {
      expect(m.group(1), '$through',
          reason: 'the comment says "${m.group(0)}"; expected_applied.json '
              'declares QA at $through');
    }
  });
}
