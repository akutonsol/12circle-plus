// M32 CN-1 · controls for the shared fake backend (m32_cn1_backend.dart).
//
// The journeys are only as strict as the fake under them. Each test here
// sends, as one actor, a request QA refuses, and checks the fake refuses it
// too (and writes nothing). Requests go straight through a SupabaseClient
// bearing that actor's token ([otherPhone]); no app code is under test.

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

void main() {
  setUp(() {
    backend = CnBackend()
      ..seedProfile(coachA, first: 'Avery', last: 'Stone', role: 'coach')
      ..seedProfile(coachB, first: 'Blake', last: 'Reyes', role: 'coach')
      ..seedProfile(clientC, first: 'Cara', last: 'Lane', role: 'client')
      ..seedProfile(clientD, first: 'Dev', last: 'Moss', role: 'client');
  });

  tearDown(() async {
    for (final p in _phones) {
      await p.dispose();
    }
    _phones.clear();
  });

  Future<void> request(String client, String coach,
      {String status = 'pending', String by = 'client'}) =>
      _as(client).from('coach_client_relationships').insert({
        'client_id': client,
        'coach_id': coach,
        'status': status,
        'initiated_by': by,
      });

  test('notifications: only to a known counterparty (118 / 129 may_notify)',
      () async {
    final note = {'type': 'x', 'title': 't', 'body': 'b', 'read': false};
    // A stranger: no coach link of any status.
    await expectLater(
        _as(clientC).from('notifications').insert({...note, 'recipient_id': coachA}),
        _refused('42501'));
    expect(backend.rows('notifications'), isEmpty);
    // After the link exists (pending is enough), both directions pass.
    await request(clientC, coachA);
    await _as(clientC).from('notifications').insert({...note, 'recipient_id': coachA});
    await _as(coachA).from('notifications').insert({...note, 'recipient_id': clientC});
    // ...but still not to someone else's coach.
    await expectLater(
        _as(clientC).from('notifications').insert({...note, 'recipient_id': coachB}),
        _refused('42501'));
    expect(backend.rows('notifications'), hasLength(2));
  });

  test('relationship insert: 113:271-285', () async {
    // Not a coach profile.
    await expectLater(request(clientC, clientD), _refused('42501'));
    // A client may not claim the coach initiated it.
    await expectLater(request(clientC, coachA, by: 'coach'), _refused('42501'));
    // Not a status a client may open with.
    await expectLater(request(clientC, coachA, status: 'cancelled'), _refused('42501'));
    // The client's own request passes.
    await request(clientC, coachA);
    // A coach may open only a PENDING row it initiated.
    await expectLater(
        _as(coachB).from('coach_client_relationships').insert({
          'client_id': clientD, 'coach_id': coachB,
          'status': 'active', 'initiated_by': 'coach',
        }),
        _refused('42501'));
    await _as(coachB).from('coach_client_relationships').insert({
      'client_id': clientD, 'coach_id': coachB,
      'status': 'pending', 'initiated_by': 'coach',
    });
    expect(backend.rows('coach_client_relationships'), hasLength(2));
  });

  test('relationship update: a coach activates only a client-initiated row; '
      'parties and initiated_by are immutable', () async {
    await _as(coachB).from('coach_client_relationships').insert({
      'client_id': clientD, 'coach_id': coachB,
      'status': 'pending', 'initiated_by': 'coach',
    });
    await expectLater(
        _as(coachB)
            .from('coach_client_relationships')
            .update({'status': 'active'})
            .eq('client_id', clientD),
        _refused('42501'));
    expect(backend.rows('coach_client_relationships').single['status'], 'pending');
    // The client may accept it.
    await _as(clientD)
        .from('coach_client_relationships')
        .update({'status': 'active'})
        .eq('client_id', clientD);
    expect(backend.rows('coach_client_relationships').single['status'], 'active');
    await expectLater(
        _as(clientD)
            .from('coach_client_relationships')
            .update({'initiated_by': 'client'})
            .eq('client_id', clientD),
        _refused('42501'));
    await expectLater(
        _as(clientD)
            .from('coach_client_relationships')
            .update({'coach_id': coachA})
            .eq('client_id', clientD),
        _refused('42501'));
  });

  test('check-in authorship: 114:60-108', () async {
    await request(clientC, coachA, status: 'active');
    await _as(clientC).from('weekly_checkins').insert({
      'id': 'w1', 'user_id': clientC, 'status': 'submitted', 'mood': 3,
      'week_number': 1, 'week_start_date': '2026-12-21', // NOT NULL (000:149-150)
    });
    // The client may not write the coach's review.
    await expectLater(
        _as(clientC).from('weekly_checkins')
            .update({'feedback_message': 'great job, me'}).eq('id', 'w1'),
        _refused('42501'));
    await expectLater(
        _as(clientC).from('weekly_checkins')
            .update({'status': 'reviewed'}).eq('id', 'w1'),
        _refused('42501'));
    // The coach may not rewrite the client's answers.
    await expectLater(
        _as(coachA).from('weekly_checkins')
            .update({'mood': 5, 'feedback_message': 'ok'}).eq('id', 'w1'),
        _refused('42501'));
    final row = backend.rows('weekly_checkins').single;
    expect((row['mood'], row['status'], row['feedback_message']),
        (3, 'submitted', null));
    // Each side's own columns pass.
    await _as(clientC).from('weekly_checkins').update({'mood': 4}).eq('id', 'w1');
    await _as(coachA).from('weekly_checkins').update(
        {'status': 'reviewed', 'feedback_message': 'ok'}).eq('id', 'w1');
    expect(backend.rows('weekly_checkins').single['status'], 'reviewed');
  });

  test('an unmodelled table is refused, never world-readable', () async {
    await expectLater(
        _as(clientC).from('messages').select(), _refused('501'));
    expect(backend.unsupported, ['table messages']);
    backend.unsupported.clear();
  });

  test('one object asked for, 0 or 2 rows: 406, and a write is not applied',
      () async {
    await expectLater(
        _as(clientC).from('user_profiles').select().eq('id', coachA).single(),
        _refused('PGRST116'));
    await request(clientC, coachA);
    await request(clientC, coachB);
    await expectLater(
        _as(clientC)
            .from('coach_client_relationships')
            .update({'request_message': 'x'})
            .eq('client_id', clientC)
            .select()
            .single(),
        _refused('PGRST116'));
    expect(
        [for (final r in backend.rows('coach_client_relationships')) r['request_message']],
        [null, null],
        reason: 'rolled back');
  });
}
