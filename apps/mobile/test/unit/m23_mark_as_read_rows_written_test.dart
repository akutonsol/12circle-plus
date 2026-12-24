import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/messaging/data/messaging_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// M23 · Item 4 (D-03 hardening). M22 made `markAsRead` write only the other
// person's UNREAD messages. Its test checked that with a fake that compared
// every value as a string, so a NULL `is_read` matched `neq.true` (Postgres
// never lets NULL match `=` or `<>`), and the one thing that told
// `eq.false` from `neq.true` was a literal check of the query string.
//
// Here the fake PostgREST applies a PATCH the way Postgres does:
//   - `col=eq.v` / `col=neq.v`: a NULL never matches either;
//   - `col=is.null|true|false`: IS NULL / IS TRUE / IS FALSE;
//   - `col=not.<op>`: NOT, where NOT of unknown (NULL) is still unknown;
//   - `or=(a.op.v,b.op.v)`: OR, three-valued;
//   - every filter must hold (AND), a key repeated included;
//   - anything else the fake does not understand is recorded and fails the
//     test in tearDown (markAsRead catches every error, so a throw alone
//     would only be "reported").
// and these tests say which ROWS end up written, not what the query looked
// like. Under these semantics `is_read=eq.false`, `is_read=is.false`,
// `is_read=neq.true` and `is_read=not.eq.true` select exactly the same rows
// of a boolean column (NULL in none of them), so a
// behavioural test cannot (and should not) tell them apart. The M22 test
// pins the form chosen in two ways: its literal check catches `neq.true`,
// and its fake rejects the `is.` and `not.` operators, which catches
// `is.false` and `not.eq.true`. That is recorded, not hidden: see the
// mutation table in cplus-run/mission23/focused/D03_mutants/.
//
// Characterization + hardening tests: they pass on the M22 code. The D-03
// defect itself was shown failing in M22 (mission22/failfirst/D03_before.log).

const _me = '00000000-0000-4000-8000-0000000d23aa';
const _them = '00000000-0000-4000-8000-0000000d23bb';
const _stranger = '00000000-0000-4000-8000-0000000d23cc';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': _me,
        'role': 'authenticated',
        'exp': exp,
        'aud': 'authenticated'
      })}.'
      'not-verified-client-side';
}

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => jsonEncode({
        'access_token': _jwt(),
        'token_type': 'bearer',
        'expires_in': 315360000,
        'refresh_token': 'test-refresh',
        'user': {
          'id': _me,
          'app_metadata': {},
          'user_metadata': {},
          'aud': 'authenticated',
          'created_at': '2026-01-01T00:00:00Z',
        },
      });
  @override
  Future<bool> hasAccessToken() async => true;
  @override
  Future<void> persistSession(String persistSessionString) async {}
  @override
  Future<void> removePersistedSession() async {}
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

/// A `messages` table behind a PostgREST that filters a PATCH as Postgres
/// would.
class _Server extends http.BaseClient {
  List<Map<String, Object?>> messages = [];

  /// Every row id written, in order, across every PATCH (a row written twice
  /// appears twice: each write is a realtime event).
  final written = <String>[];
  final patches = <Map<String, String>>[];
  final patchesAll = <Map<String, List<String>>>[];
  int failNext = 0;

  /// What the fake could not understand. Asserted empty in tearDown: the
  /// service under test catches every error, so a throw alone would only be
  /// "reported" and a test could pass for the wrong reason.
  final errors = <String>[];

  Never _reject(String why) {
    errors.add(why);
    throw StateError('fake PostgREST: $why');
  }

  static String _lit(Object? v) => '$v';

  /// SQL three-valued logic: true, false, or null (unknown). A comparison
  /// with NULL is unknown; only IS tests answer on NULL.
  bool? _eval(Map<String, Object?> row, String col, String cond) {
    if (!row.containsKey(col)) _reject('a filter on a missing column: $col');
    final v = row[col];
    if (cond.startsWith('not.')) {
      final r = _eval(row, col, cond.substring(4));
      return r == null ? null : !r;
    }
    if (cond.startsWith('eq.')) {
      return v == null ? null : _lit(v) == cond.substring(3);
    }
    if (cond.startsWith('neq.')) {
      return v == null ? null : _lit(v) != cond.substring(4);
    }
    switch (cond) {
      case 'is.null':
        return v == null;
      case 'is.true':
        return v == true;
      case 'is.false':
        return v == false;
    }
    _reject('unsupported filter $col=$cond');
  }

  /// `or=(a.op.v,b.op.v)`, three-valued. No nesting.
  bool? _or(Map<String, Object?> row, String value) {
    if (!value.startsWith('(') || !value.endsWith(')')) {
      _reject('unsupported or=$value');
    }
    final inner = value.substring(1, value.length - 1);
    if (inner.contains('(')) _reject('nested or=$value');
    var unknown = false;
    for (final part in inner.split(',')) {
      final i = part.indexOf('.');
      if (i < 0) _reject('unsupported or part $part');
      final r = _eval(row, part.substring(0, i), part.substring(i + 1));
      if (r == true) return true;
      if (r == null) unknown = true;
    }
    return unknown ? null : false;
  }

  /// M24 · M23-D03H-FU-2: every filter is parsed once, before any row is
  /// looked at, as PostgREST parses the request before Postgres runs it: a
  /// filter it cannot read is refused (400) whether or not a row exists. It
  /// was checked only when a row reached it, so on an empty thread a
  /// malformed filter went unseen. (Missing columns are still found per row:
  /// the fake has no schema.)
  void _parse(Map<String, List<String>> all) {
    void cond(String col, String c) {
      while (c.startsWith('not.')) {
        c = c.substring(4);
      }
      if (c.startsWith('eq.') || c.startsWith('neq.')) return;
      if (const {'is.null', 'is.true', 'is.false'}.contains(c)) return;
      _reject('unsupported filter $col=$c');
    }

    for (final MapEntry(key: k, value: vs) in all.entries) {
      if (k == 'select') continue;
      for (final v in vs) {
        if (k != 'or') {
          cond(k, v);
          continue;
        }
        if (!v.startsWith('(') || !v.endsWith(')')) {
          _reject('unsupported or=$v');
        }
        final inner = v.substring(1, v.length - 1);
        if (inner.contains('(')) _reject('nested or=$v');
        for (final part in inner.split(',')) {
          final i = part.indexOf('.');
          if (i < 0) _reject('unsupported or part $part');
          cond(part.substring(0, i), part.substring(i + 1));
        }
      }
    }
  }

  /// A row is updated only where every filter is TRUE (not false, not
  /// unknown), a repeated key included (PostgREST ANDs them).
  bool _matches(Map<String, Object?> row, Map<String, List<String>> all) {
    for (final MapEntry(key: k, value: vs) in all.entries) {
      if (k == 'select') continue;
      for (final v in vs) {
        if ((k == 'or' ? _or(row, v) : _eval(row, k, v)) != true) return false;
      }
    }
    return true;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final q = request.url.queryParameters;
    if (request.method == 'PATCH' && request.url.path.endsWith('/messages')) {
      patches.add(q);
      patchesAll.add(request.url.queryParametersAll);
      if (failNext > 0) {
        failNext--;
        return http.StreamedResponse(
            Stream.value(utf8.encode('{"message":"boom","code":"XX000"}')), 500,
            request: request, headers: {'content-type': 'application/json'});
      }
      final body =
          jsonDecode(await (request as http.Request).finalize().bytesToString())
              as Map;
      final all = request.url.queryParametersAll;
      if (all.keys.every((k) => k == 'select')) {
        _reject('an unfiltered UPDATE of messages');
      }
      _parse(all);
      for (final row in messages) {
        if (!_matches(row, all)) continue;
        row.addAll(body.cast<String, Object?>());
        written.add(row['id'] as String);
      }
    }
    return http.StreamedResponse(Stream.value(utf8.encode('[]')), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

Map<String, Object?> _msg(String id, String from, Object? read,
        {String conv = 'c1'}) =>
    {'id': id, 'conversation_id': conv, 'sender_id': from, 'is_read': read};

void main() {
  final server = _Server();
  late List<AppFailure> failures;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  setUp(() {
    server
      ..messages = []
      ..written.clear()
      ..patches.clear()
      ..patchesAll.clear()
      ..errors.clear()
      ..failNext = 0;
    failures = [];
    setFailureSink(failures.add);
  });
  tearDown(() {
    resetFailureSink();
    expect(server.errors, isEmpty,
        reason: 'the fake was sent something it does not understand');
  });

  Map<Object?, Object?> state() =>
      {for (final m in server.messages) m['id']: m['is_read']};

  test('one unread message from them is the one row written', () async {
    server.messages = [_msg('u', _them, false)];
    await MessagingService().markAsRead('c1');
    expect(server.written, ['u']);
    expect(state(), {'u': true});
  });

  test('their already-read messages are not rewritten', () async {
    server.messages = [
      for (var i = 0; i < 20; i++) _msg('r$i', _them, true),
    ];
    await MessagingService().markAsRead('c1');
    expect(server.written, isEmpty);
  });

  test('my own messages are not touched, read or not', () async {
    server.messages = [_msg('m1', _me, false), _msg('m2', _me, true)];
    await MessagingService().markAsRead('c1');
    expect(server.written, isEmpty);
    expect(state(), {'m1': false, 'm2': true});
  });

  test('another conversation is not touched, from them or a stranger',
      () async {
    server.messages = [
      _msg('x1', _them, false, conv: 'c2'),
      _msg('x2', _stranger, false, conv: 'c3'),
    ];
    await MessagingService().markAsRead('c1');
    expect(server.written, isEmpty);
    expect(state(), {'x1': false, 'x2': false});
  });

  test('a row with no is_read value is left as it is (as Postgres does)',
      () async {
    // NULL = false and NULL <> true are both unknown in SQL, so any of the
    // equivalent unread filters leaves it alone; the M22 fake wrote it.
    server.messages = [_msg('n', _them, null), _msg('u', _them, false)];
    await MessagingService().markAsRead('c1');
    expect(server.written, ['u']);
    expect(state(), {'n': null, 'u': true});
  });

  test('a second open writes nothing', () async {
    server.messages = [
      _msg('a', _them, false),
      _msg('b', _them, false),
      _msg('c', _them, true),
    ];
    await MessagingService().markAsRead('c1');
    expect(server.written, unorderedEquals(['a', 'b']));
    server.written.clear();
    await MessagingService().markAsRead('c1');
    await MessagingService().markAsRead('c1');
    expect(server.written, isEmpty,
        reason: 'each repeat would be a realtime event per row');
  });

  test('an empty conversation writes nothing and reports nothing', () async {
    await MessagingService().markAsRead('c1');
    expect(server.written, isEmpty);
    expect(failures, isEmpty);
  });

  test('the whole mixed thread: exactly their unread rows', () async {
    server.messages = [
      for (var i = 0; i < 30; i++) _msg('old$i', _them, true),
      _msg('new1', _them, false),
      _msg('new2', _them, false),
      _msg('null', _them, null),
      _msg('mine', _me, false),
      _msg('other', _them, false, conv: 'c2'),
    ];
    await MessagingService().markAsRead('c1');
    expect(server.written, unorderedEquals(['new1', 'new2']));
    expect(server.patches, hasLength(1), reason: 'one UPDATE, not per row');
  });

  test('the UPDATE is scoped to this conversation and not to my messages',
      () async {
    await MessagingService().markAsRead('c1');
    final p = server.patches.single;
    expect(p['conversation_id'], 'eq.c1');
    expect(p['sender_id'], 'neq.$_me');
    expect(p.keys.toSet(), {'conversation_id', 'sender_id', 'is_read'},
        reason: 'no other filter, and none of these three missing');
    expect(
        server.patchesAll.single.entries
            .where((e) => e.value.length != 1)
            .map((e) => e.key),
        isEmpty,
        reason: 'each filter once (a repeated key is ANDed by PostgREST)');
  });

  test(
      'a failed write is reported once and not thrown; the next open '
      'writes the rows', () async {
    server
      ..messages = [_msg('u', _them, false)]
      ..failNext = 1;
    await MessagingService().markAsRead('c1');
    expect(server.written, isEmpty);
    expect(failures, hasLength(1));
    expect(failures.single.origin, 'MessagingService.markAsRead');
    await MessagingService().markAsRead('c1');
    expect(server.written, ['u']);
    expect(failures, hasLength(1), reason: 'the retry succeeded');
  });

  // M24 · M23-D03H-P3-4: two cases the review listed as not covered.
  test('two opens at once: each unread row is written once', () async {
    // Postgres (READ COMMITTED): the second UPDATE waits on the first's row
    // locks, re-checks `is_read = false` and skips those rows. The fake
    // applies each PATCH whole, without an await inside, which is the same.
    server.messages = [
      _msg('a', _them, false),
      _msg('b', _them, false),
      _msg('c', _them, true),
    ];
    await Future.wait([
      MessagingService().markAsRead('c1'),
      MessagingService().markAsRead('c1')
    ]);
    expect(server.patches, hasLength(2), reason: 'premise: both were sent');
    expect(server.written, unorderedEquals(['a', 'b']),
        reason: 'each row once: one realtime event per row, not two');
    expect(failures, isEmpty);
  });

  test('a message with no sender_id is not written (NULL is not "not me")',
      () async {
    // `sender_id <> me` is unknown for NULL, so Postgres leaves the row. Only
    // the service role can create such a row (the INSERT policy requires
    // sender_id = auth.uid()); it is pinned as it is.
    server.messages = [
      _msg('nobody', 'x', false)..['sender_id'] = null,
      _msg('u', _them, false),
    ];
    await MessagingService().markAsRead('c1');
    expect(server.written, ['u']);
    expect(state(), {'nobody': false, 'u': true});
  });

  test('signed out: nothing is asked', () async {
    // It signs out, and restores the session after: order does not matter.
    addTearDown(() async {
      await Supabase.instance.client.auth
          .recoverSession((await _SeededSession().accessToken())!);
    });
    await Supabase.instance.client.auth.signOut(scope: SignOutScope.local);
    server.messages = [_msg('u', _them, false)];
    await MessagingService().markAsRead('c1');
    expect(server.patches, isEmpty);
    expect(server.written, isEmpty);
  });
}
