import 'dart:convert';

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';
import '../support/two_member_postgrest.dart' show signInAs;

// Mission 25 · W4 · REVIEW_W2b R2: the same gap as W2b G, in the two sibling
// coach reads of the same file. `clientCheckinsProvider` reads the coach's
// client ids, then this week's `weekly_checkins`; `coachClientsProvider` reads
// the relationships, then `user_profiles`, then `workout_program_assignments`.
// If the coach signed out, or coach B signed in, while an earlier read was in
// flight, the next read went out under the next token (or none) with the
// last coach's client ids. The answer was thrown away (`ownedRead`), but the
// request was made.
//
// Now the account is checked after each read and before the next, with the
// same predicate (`accountLeft`) and StateError form as W2b G's week read and
// the triage `_stillMine`. The error is never shown (`ownedRead` marks it as
// the coach's who left).
//
// MOCKED: a signed-in Supabase (support/row_checking_postgrest.dart); the
// read before the gap is held while the account changes.
// HOW TO SEE IT FAIL: coach_dashboard_screen.dart from
// cplus-run/mission25/impl/W4/before/ (logs/R2_before.log).

const _uid = '00000000-0000-4000-8000-0000000c3512';
const _uidB = '00000000-0000-4000-8000-0000000c35b2';

/// Whose token a request carried: the JWT's `sub`, or 'anon'.
String _who(http.BaseRequest r) {
  final auth = r.headers['Authorization'] ?? r.headers['authorization'] ?? '';
  final parts = auth.replaceFirst('Bearer ', '').split('.');
  if (parts.length != 3) return 'anon';
  try {
    final claims =
        jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))))
            as Map;
    return '${claims['sub'] ?? 'anon'}';
  } on FormatException {
    return 'anon';
  }
}

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// Every GET: `table`, its query, and `who` asked.
  final asked = <Map<String, String>>[];

  /// Runs before a read of the table it is keyed by is answered.
  final before = <String, Future<void> Function()>{};

  @override
  void reset() {
    super.reset();
    asked.clear();
    before.clear();
    reads['coach_client_relationships'] = [
      {'client_id': 'client-a'},
      {'client_id': 'client-b'},
    ];
    reads['user_profiles'] = [
      {'id': 'client-a', 'first_name': 'Ana'},
      {'id': 'client-b', 'first_name': 'Ben'},
    ];
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method == 'GET' && request.url.path.contains('/rest/v1/')) {
      final table = request.url.path.split('/').last;
      asked.add({
        'table': table,
        ...request.url.queryParameters,
        'who': _who(request)
      });
      await before[table]?.call();
    }
    return super.send(request);
  }

  Iterable<Map<String, String>> of(String table) =>
      asked.where((q) => q['table'] == table);
}

void main() {
  final server = _Server();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() async {
    // The cases sign coach B in or sign out; each starts as the coach.
    if (Supabase.instance.client.auth.currentUser?.id != _uid) {
      await restoreSeededSession(server);
    }
    server.reset();
  });

  Future<List<Map<String, dynamic>>> read(
      FutureProvider<List<Map<String, dynamic>>> provider) async {
    final c = ProviderContainer(overrides: [
      // Both providers follow a table live; no realtime socket here.
      tableTickerProvider.overrideWith((ref, table) => Stream.value(0)),
      currentUserProvider
          .overrideWithValue(Supabase.instance.client.auth.currentUser),
    ]);
    addTearDown(c.dispose);
    c.listen(provider, (_, __) {});
    return c.read(provider.future);
  }

  /// Runs [change] once, while [table] is being read.
  void changeDuring(
      String table, Future<void> Function() change, void Function() done) {
    server.before[table] = () async {
      server.before.remove(table);
      await change();
      done();
    };
  }

  for (final (what, change, next) in [
    ('coach B signs in', () => signInAs(_uidB), _uidB),
    (
      'the coach signs out',
      () => Supabase.instance.client.auth.signOut(scope: SignOutScope.local),
      'anon'
    ),
  ]) {
    String nobodyOrB() => next == 'anon' ? 'nobody' : 'B';
    Object? premiseAccount() => next == 'anon' ? isNull : next;

    group(what, () {
      test(
          'while the client ids are read for the check-ins: weekly_checkins '
          'never goes out', () async {
        var changed = false;
        changeDuring(
            'coach_client_relationships', change, () => changed = true);
        Object? thrown;
        try {
          await read(clientCheckinsProvider);
        } catch (e) {
          thrown = e;
        }
        expect(changed, isTrue, reason: 'premise: the client ids were asked');
        expect(server.of('coach_client_relationships').map((q) => q['who']),
            [_uid],
            reason: 'premise: asked as the coach');
        expect(Supabase.instance.client.auth.currentUser?.id, premiseAccount(),
            reason: 'premise: the account changed');
        expect(server.of('weekly_checkins'), isEmpty,
            reason: 'THE defect: this week\'s check-ins were asked for after '
                'the account had changed (as ${nobodyOrB()}), with the last '
                'coach\'s client ids: '
                '${server.of('weekly_checkins').map((q) => q['who']).toList()}');
        expect('$thrown', contains('signed-in account changed'),
            reason: 'the read stops, as the week\'s workouts read does');
      });

      test(
          'while the relationships are read for the roster: neither '
          'user_profiles nor the assignments go out', () async {
        var changed = false;
        changeDuring(
            'coach_client_relationships', change, () => changed = true);
        Object? thrown;
        try {
          await read(coachClientsProvider);
        } catch (e) {
          thrown = e;
        }
        expect(changed, isTrue, reason: 'premise');
        expect(server.of('coach_client_relationships').map((q) => q['who']),
            [_uid],
            reason: 'premise: asked as the coach');
        expect(Supabase.instance.client.auth.currentUser?.id, premiseAccount(),
            reason: 'premise: the account changed');
        expect(
            server
                .of('user_profiles')
                .followedBy(server.of('workout_program_assignments')),
            isEmpty,
            reason: 'THE defect: the roster\'s next reads went out after the '
                'account had changed (as ${nobodyOrB()}), with the last '
                'coach\'s client ids: '
                '${server.asked.skip(1).map((q) => '${q['table']}:${q['who']}').toList()}');
        expect('$thrown', contains('signed-in account changed'));
      });

      test(
          'while the profiles are read for the roster: the assignments '
          'never go out', () async {
        var changed = false;
        changeDuring('user_profiles', change, () => changed = true);
        Object? thrown;
        try {
          await read(coachClientsProvider);
        } catch (e) {
          thrown = e;
        }
        expect(changed, isTrue, reason: 'premise');
        expect(server.of('user_profiles').map((q) => q['who']), [_uid],
            reason: 'premise: the profiles were asked as the coach');
        expect(Supabase.instance.client.auth.currentUser?.id, premiseAccount(),
            reason: 'premise: the account changed');
        expect(server.of('workout_program_assignments'), isEmpty,
            reason: 'THE defect: the assignments were asked for after the '
                'account had changed (as ${nobodyOrB()}), with the last '
                'coach\'s client ids: '
                '${server.of('workout_program_assignments').map((q) => q['who']).toList()}');
        expect('$thrown', contains('signed-in account changed'));
      });
    });
  }

  test('control: no change — the check-ins are asked as the coach', () async {
    await read(clientCheckinsProvider);
    expect(server.of('weekly_checkins').map((q) => q['who']), [_uid]);
    expect(server.of('weekly_checkins').single['user_id'],
        allOf(contains('client-a'), contains('client-b')));
  });

  test('control: no change — the roster reads all go out as the coach',
      () async {
    final rows = await read(coachClientsProvider);
    expect(rows.map((r) => r['id']), ['client-a', 'client-b']);
    expect(server.asked.map((q) => '${q['table']}:${q['who']}'), [
      'coach_client_relationships:$_uid',
      'user_profiles:$_uid',
      'workout_program_assignments:$_uid',
    ]);
  });

  test('control: no clients — nothing more is asked, and no error', () async {
    server.reads['coach_client_relationships'] = [];
    expect(await read(clientCheckinsProvider), isEmpty);
    expect(await read(coachClientsProvider), isEmpty);
    expect(server.asked.map((q) => q['table']),
        ['coach_client_relationships', 'coach_client_relationships']);
  });
}
