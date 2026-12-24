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

// Mission 25 · W2b · G (REVIEW_W3b G2): the coach Overview's "workouts this
// week" (`clientWorkoutLogsProvider`) reads the coach's client ids, then the
// sessions a page at a time. REVIEW_W3 F4 checked the account before every
// page AFTER the first; page 1 went out straight after the client-ids read.
// If the coach signed out, or coach B signed in, while that read was in
// flight, page 1 went out under the next token (or none) with the ids just
// read. The answer was thrown away (`ownedRead`), but the request was made.
//
// Now the account is checked right after the client-ids read too, as the
// other paged coach reads do (coach_triage_provider `_stillMine`,
// compliance_service `stillMine`): the same check (`accountLeft`) and the
// same StateError form. The error is never shown (`ownedRead` marks it as the
// coach's who left).
//
// MOCKED: a signed-in Supabase (support/row_checking_postgrest.dart); the
// client-ids read is held while the account changes.
// HOW TO SEE IT FAIL: coach_dashboard_screen.dart from
// cplus-run/mission25/impl/W2b/before/ (logs/G_before.log).

const _uid = '00000000-0000-4000-8000-0000000c3511';
const _uidB = '00000000-0000-4000-8000-0000000c35b1';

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

  /// Each `workout_sessions` read: its query, and `who` asked.
  final queries = <Map<String, String>>[];

  /// Who asked for the coach's client ids.
  final relationsAskedBy = <String>[];

  /// Runs before the client-ids read is answered.
  Future<void> Function()? onRelations;

  @override
  void reset() {
    super.reset();
    queries.clear();
    relationsAskedBy.clear();
    onRelations = null;
    reads['coach_client_relationships'] = [
      {'client_id': 'client-a'},
      {'client_id': 'client-b'},
    ];
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    if (request.method == 'GET' &&
        u.path.endsWith('/rest/v1/coach_client_relationships')) {
      relationsAskedBy.add(_who(request));
      await onRelations?.call();
      return super.send(request);
    }
    if (request.method == 'GET' &&
        u.path.endsWith('/rest/v1/workout_sessions')) {
      queries.add({...u.queryParameters, 'who': _who(request)});
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(const []))), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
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

  Future<List<Map<String, dynamic>>> read() async {
    final c = ProviderContainer(overrides: [
      // The provider follows workout_sessions live; no realtime socket here.
      tableTickerProvider.overrideWith((ref, table) => Stream.value(0)),
      currentUserProvider
          .overrideWithValue(Supabase.instance.client.auth.currentUser),
    ]);
    addTearDown(c.dispose);
    c.listen(clientWorkoutLogsProvider, (_, __) {});
    return c.read(clientWorkoutLogsProvider.future);
  }

  for (final (what, change, next) in [
    ('coach B signs in', () => signInAs(_uidB), _uidB),
    (
      'the coach signs out',
      () => Supabase.instance.client.auth.signOut(scope: SignOutScope.local),
      'anon'
    ),
  ]) {
    test('$what while the client ids are read: page 1 never goes out',
        () async {
      var changed = false;
      server.onRelations = () async {
        if (!changed) {
          changed = true;
          await change();
        }
      };
      Object? thrown;
      try {
        await read();
      } catch (e) {
        thrown = e;
      }
      expect(changed, isTrue, reason: 'premise: the client ids were asked');
      expect(server.relationsAskedBy, [_uid],
          reason: 'premise: asked as the coach');
      expect(Supabase.instance.client.auth.currentUser?.id,
          next == 'anon' ? isNull : next,
          reason: 'premise: the account changed');
      expect(server.queries, isEmpty,
          reason: 'THE defect: page 1 of the week\'s sessions went out after '
              'the account had changed (as ${next == 'anon' ? 'nobody' : 'B'}'
              '), with the last coach\'s client ids: '
              '${server.queries.map((q) => q['who']).toList()}');
      expect('$thrown', contains('signed-in account changed'),
          reason: 'the read stops, as the other paged coach reads do');
    });
  }

  test('control: no change — page 1 goes out as the coach', () async {
    final rows = await read();
    expect(rows, isEmpty);
    expect(server.relationsAskedBy, [_uid]);
    expect(server.queries.map((q) => q['who']), [_uid]);
    expect(server.queries.single['user_id'],
        allOf(contains('client-a'), contains('client-b')));
  });

  test('control: no clients — nothing more is asked, and no error', () async {
    server.reads['coach_client_relationships'] = [];
    final rows = await read();
    expect(rows, isEmpty);
    expect(server.queries, isEmpty);
  });
}
