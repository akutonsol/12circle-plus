import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/notifications/domain/notification_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 25 · W7 · I4A-06 (REVIEW_I4_ASYNC §3): NotificationsNotifier had no
// read token. `_load` (the first read, Try again, pull to refresh) wrote its
// answer whatever happened while it was out:
//  (a) a refresh is out; the member taps a notification, the mark-read lands
//      and the row shows read; the refresh then answers with the snapshot it
//      read BEFORE the mark, and the row shows unread again;
//  (b) the same with a delete: the deleted notification comes back;
//  (c) two refreshes: the older answer, arriving last, replaced the newer.
// Now `_load` copies PostNotifier's `_reads` / `_edits` (community_provider):
// an answer is shown only while no later read has begun, and one read before
// a confirmed change (or a live-feed update) is not shown; the list is read
// again.
//
// Deterministic: the refresh's GET is HELD (its answer fixed when it
// arrives, as PostgREST's is) and released only after the change has landed.
//
// MOCKED: PostgREST over an in-memory notifications table (a seeded member's
// session; the live feed's socket cannot connect, 127.0.0.1:1).
// HOW TO SEE IT FAIL: notification_provider.dart from
// cplus-run/mission25/impl/W7/before/ (logs/I4A-06_before.log).

const _uid = '00000000-0000-4000-8000-0000000004a6';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': _uid,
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
          'id': _uid,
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

Map<String, Object?> _row(String id, String title, int minute) => {
      'id': id,
      'recipient_id': _uid,
      'type': 'general',
      'title': title,
      'body': 'Body',
      'read': false,
      'created_at': '2026-12-10T09:${'$minute'.padLeft(2, '0')}:00+00:00',
    };

/// The member's notifications, newest first. A GET is answered with the rows
/// as they are when it ARRIVES; [holdNextGet] holds the next one's answer.
class _Server extends http.BaseClient {
  final rows = <Map<String, Object?>>[];
  var gets = 0;
  Completer<void>? _hold;
  Completer<void>? _arrived;

  /// Holds the next GET; completes the returned future when it has arrived.
  (Completer<void> release, Future<void> arrived) holdNextGet() {
    _hold = Completer<void>();
    _arrived = Completer<void>();
    return (_hold!, _arrived!.future);
  }

  void reset() {
    rows.clear();
    gets = 0;
    requests = 0;
    _out.clear();
    _hold = null;
    _arrived = null;
  }

  List<Map<String, Object?>> _sorted() => [
        for (final r in rows) {...r}
      ]..sort((a, b) =>
          (b['created_at'] as String).compareTo(a['created_at'] as String));

  /// M26 · W5 · M25-TIA-11: every request that came, and those still out
  /// (with the hold each waits on, if any).
  var requests = 0;
  final _out = <Completer<void>?>[];

  /// Every request answered, or held by a hold the test has not released.
  bool get idle => _out.every((h) => h != null && !h.isCompleted);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests++;
    // [_send] takes the hold before its first await.
    final hold = request.method == 'GET' ? _hold : null;
    _out.add(hold);
    try {
      return await _send(request);
    } finally {
      _out.remove(hold);
    }
  }

  Future<http.StreamedResponse> _send(http.BaseRequest request) async {
    final q = request.url.queryParameters;
    final id = q['id']?.replaceFirst('eq.', '');
    switch (request.method) {
      case 'GET':
        gets++;
        final answer = _sorted();
        final hold = _hold;
        if (hold != null) {
          _hold = null;
          _arrived!.complete();
          await hold.future;
        }
        return _json(answer, request);
      case 'PATCH':
        final body = jsonDecode((request as http.Request).body) as Map;
        final hit = [
          for (final r in rows)
            if (id == null || r['id'] == id) r
        ];
        for (final r in hit) {
          r.addAll(body.cast<String, Object?>());
        }
        return _json([
          for (final r in hit) {'id': r['id']}
        ], request);
      case 'DELETE':
        final hit = [
          for (final r in rows)
            if (r['id'] == id) {'id': r['id']}
        ];
        rows.removeWhere((r) => r['id'] == id);
        return _json(hit, request);
    }
    return _json([], request);
  }

  http.StreamedResponse _json(Object? body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

Future<void> _until(bool Function() ok, String what) async {
  for (var i = 0; i < 300; i++) {
    if (ok()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('timed out waiting for $what');
}

/// Lets every answer that is not held arrive.
///
/// M26 · W5 · M25-TIA-11: was a fixed 10 x 10 ms of real time, which a slow
/// second read could outlast. The old 100 ms is now only a floor: it also
/// waits until every request is answered (or held by the test on purpose)
/// and 8 rounds in a row brought no new request. It fails, naming what never
/// settled.
Future<void> _settle(_Server server) async {
  final clock = Stopwatch()..start();
  var still = 0;
  var seen = -1;
  // M27 · B7 · D-21 (W5-5): also at least the 10 event-loop turns of the
  // old fixed waits (10 x 10 ms), however slow the machine.
  var turns = 0;
  while (still < 8 ||
      turns < 10 ||
      clock.elapsed < const Duration(milliseconds: 100)) {
    if (clock.elapsed > const Duration(seconds: 25)) {
      fail('never settled: idle ${server.idle}, ${server.requests} requests');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
    turns++;
    final now = server.requests;
    still = server.idle && now == seen ? still + 1 : 0;
    seen = now;
  }
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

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
    server.reset();
    server.rows
      ..add(_row('n1', 'First', 1))
      ..add(_row('n2', 'Second', 2));
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<NotificationsNotifier> loaded() async {
    final n = NotificationsNotifier();
    addTearDown(n.dispose);
    await _until(
        () => n.state.hasValue && !n.state.isLoading, 'the first read');
    await _settle(server);
    return n;
  }

  Map<String, bool> shown(NotificationsNotifier n) =>
      {for (final x in n.state.value!) x.id: x.read};

  test(
      'THE defect (a): a refresh read before a mark-read does not show the row '
      'unread again', () async {
    final n = await loaded();
    final (release, arrived) = server.holdNextGet();
    final refresh = n.refresh();
    await arrived; // its answer is fixed now: n1 unread
    expect(await n.markRead('n1'), isTrue);
    expect(shown(n)['n1'], isTrue, reason: 'premise: the mark is shown');
    final before = server.gets;
    release.complete();
    await refresh;
    await _settle(server);
    expect(shown(n), {'n2': false, 'n1': true},
        reason: 'I4A-06: the older snapshot showed n1 unread again');
    expect(server.gets, greaterThan(before),
        reason: 'the list is read again, not left as it was');
    expect(server.rows.firstWhere((r) => r['id'] == 'n1')['read'], isTrue);
  });

  test(
      'THE defect (b): a refresh read before a delete does not bring the row '
      'back', () async {
    final n = await loaded();
    final (release, arrived) = server.holdNextGet();
    final refresh = n.refresh();
    await arrived;
    expect(await n.delete('n1'), isTrue);
    expect(shown(n).keys, ['n2'], reason: 'premise: the delete is shown');
    release.complete();
    await refresh;
    await _settle(server);
    expect(shown(n).keys, ['n2'],
        reason: 'I4A-06: the deleted notification came back');
  });

  test(
      'THE defect (c): an older refresh arriving last does not replace a newer '
      'one', () async {
    final n = await loaded();
    final (release, arrived) = server.holdNextGet();
    final older = n.refresh();
    await arrived; // answer fixed: n1, n2
    server.rows.add(_row('n3', 'Third', 3));
    await n.refresh(); // not held: n3, n2, n1
    expect(shown(n).keys, ['n3', 'n2', 'n1'], reason: 'premise');
    release.complete();
    await older;
    await _settle(server);
    expect(shown(n).keys, ['n3', 'n2', 'n1'],
        reason: 'I4A-06: the older answer put n3 out of the list');
  });

  test(
      'CONTROL: a refresh with nothing changed meanwhile shows its answer, '
      'read once', () async {
    final n = await loaded();
    server.rows.add(_row('n3', 'Third', 3));
    final before = server.gets;
    await n.refresh();
    await _settle(server);
    expect(shown(n).keys, ['n3', 'n2', 'n1']);
    expect(server.gets, before + 1);
    expect(n.state.isLoading, isFalse);
  });

  test(
      'CONTROL: a failed mark-read during a refresh is no change: the '
      "refresh's answer is shown, read once", () async {
    final n = await loaded();
    final (release, arrived) = server.holdNextGet();
    final refresh = n.refresh();
    await arrived;
    expect(await n.markRead('missing'), isFalse,
        reason: 'no row was marked: a failure');
    final before = server.gets;
    release.complete();
    await refresh;
    await _settle(server);
    expect(shown(n), {'n2': false, 'n1': false});
    expect(server.gets, before, reason: 'nothing changed: no second read');
  });
}
