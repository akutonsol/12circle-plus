import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

// Mission 25 · W3 · PS-I4-08 (REVIEW_I4_PAGINATION_STORAGE I4-08; the coach
// bell): the coach's unread count was the unread rows WITHIN the live window,
// the newest [coachNotificationsShown] (50) notifications. A coach whose 50
// newest were read but who had older unread ones was shown no badge at all;
// one with 3 unread in the window and more behind it was shown 3.
//
// When the window is full (older notifications may exist), the count is now
// the server's exact count of the coach's unread notifications (a HEAD with
// `Prefer: count=exact`), re-read whenever the live list changes. A window
// that is not full holds all of them, so its own count is exact and nothing
// more is read.
// A count that cannot be read is reported and the window's count is shown, as
// before (no new state). The badge itself is unchanged ("9+" above 9).
//
// Harness: the provider run for real against a fake PostgREST and a fake
// realtime socket (as coach_notifications_failure_is_said_test). MOCKED.
// HOW TO SEE IT FAIL: coach_dashboard_screen.dart from
// cplus-run/mission25/impl/W3/before/ (logs/PS-I4-08_before.log).
//
// REVIEW_W3 F1/F2 (added): a re-count that fails AFTER one that worked shows
// the window's count, not the last count (Riverpod keeps the previous value
// through an error); a failed count is recorded exactly once; and across an
// account change (coach B signs in, or the coach signs out) nothing more is
// asked for coach A and A's count is never shown. HOW TO SEE F1 FAIL:
// coach_dashboard_screen.dart from cplus-run/mission25/impl/W3/after_v1/
// (logs/PS-I4-08_F1_before.log).

const _uid = '00000000-0000-4000-8000-0000000c3a08';
const _uidB = '00000000-0000-4000-8000-0000000c3b08';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

/// The token is read, never verified client-side.
String _jwt([String uid = _uid]) {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': uid,
        'role': 'authenticated',
        'exp': exp,
        'aud': 'authenticated'
      })}.'
      'not-verified-client-side';
}

/// A session of [uid], as GoTrue stores it.
String _session([String uid = _uid]) => jsonEncode({
      'access_token': _jwt(uid),
      'token_type': 'bearer',
      'expires_in': 315360000,
      'refresh_token': 'test-refresh-$uid',
      'user': {
        'id': uid,
        'app_metadata': {},
        'user_metadata': {},
        'aud': 'authenticated',
        'created_at': '2026-01-01T00:00:00Z',
      },
    });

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

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => _session();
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

/// PostgREST: the live window's read (`GET`, newest first) answers [window]
/// (coach B's: [windowB]); an exact count of the coach's unread ones
/// (`Prefer: count=exact`, a HEAD with no body, the count in Content-Range,
/// as PostgREST answers it) answers [unreadTotal] ([unreadTotalB]), or a
/// failure. Each count query is kept with whose token it carried (`who`).
class _Server extends http.BaseClient {
  final window = <Map<String, Object?>>[];
  final windowB = <Map<String, Object?>>[];
  int unreadTotal = 0;
  int unreadTotalB = 0;
  bool countFails = false;
  final countQueries = <Map<String, String>>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/notifications')) {
      final forB = request.url.queryParameters['recipient_id'] == 'eq.$_uidB';
      if (request.headers['Prefer']?.contains('count=') ?? false) {
        countQueries
            .add({...request.url.queryParameters, 'who': _who(request)});
        if (countFails) return _json({'message': 'offline'}, 500, request);
        final n = forB ? unreadTotalB : unreadTotal;
        return http.StreamedResponse(const Stream.empty(), 200,
            request: request,
            headers: {
              'content-type': 'application/json',
              'content-range': n == 0 ? '*/0' : '0-${n - 1}/$n',
            });
      }
      return _json(forB ? windowB : window, 200, request);
    }
    return _json([], 200, request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

/// The realtime server end of the socket: answers joins, heartbeats and
/// leaves, and pushes `postgres_changes` to every channel still joined.
class _Realtime {
  _FakeSocket? _socket;
  final joined = <String, List<Map<String, dynamic>>>{};

  /// A fresh socket per connection, as a real one would be.
  WebSocketChannel connect(String url, Map<String, String> headers) {
    joined.clear();
    return _socket = _FakeSocket(this);
  }

  void _receive(String raw) {
    final msg = jsonDecode(raw) as Map<String, dynamic>;
    final topic = msg['topic'] as String;
    final event = msg['event'] as String;
    final ref = msg['ref'];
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
      'ref': ref,
    });
  }

  void _send(Map<String, dynamic> m) {
    final socket = _socket;
    if (socket != null && !socket.toClient.isClosed) {
      socket.toClient.add(jsonEncode(m));
    }
  }

  /// An INSERT into `notifications`, delivered as the realtime server would.
  void insert(Map<String, Object?> record) => _change('INSERT', record);

  /// An UPDATE of a `notifications` row (e.g. marked read).
  void update(Map<String, Object?> record) => _change('UPDATE', record);

  void _change(String type, Map<String, Object?> record) {
    for (final e in joined.entries) {
      _send({
        'topic': e.key,
        'event': 'postgres_changes',
        'payload': {
          'ids': [for (final f in e.value) f['id']],
          'data': {
            'type': type,
            'schema': 'public',
            'table': 'notifications',
            'commit_timestamp': '2026-11-12T10:00:00Z',
            'columns': [
              for (final k in record.keys) {'name': k, 'type': 'text'},
            ],
            'record': record,
            if (type == 'UPDATE') 'old_record': {'id': record['id']},
            'errors': null,
          },
        },
        'ref': null,
      });
    }
  }
}

/// Only what the realtime client uses; anything else fails loudly.
class _FakeSocket implements WebSocketChannel {
  final _Realtime server;
  final toClient = StreamController<String>();
  late final WebSocketSink _sink = _FakeSink(server, this);
  _FakeSocket(this.server);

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

class _FakeSink implements WebSocketSink {
  final _Realtime server;
  final _FakeSocket socket;
  _FakeSink(this.server, this.socket);

  @override
  void add(dynamic data) => server._receive(data as String);
  @override
  Future<void> close([int? closeCode, String? closeReason]) =>
      socket.toClient.close();
  @override
  Future<void> get done => Completer<void>().future;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, Object?> _notification(int i,
        {bool read = false, String to = _uid}) =>
    {
      'id': '${to == _uid ? 'n' : 'b'}-${i.toString().padLeft(3, '0')}',
      'recipient_id': to,
      'type': 'new_client',
      'title': 'New client $i',
      'body': '',
      'read': read,
      // Newest first: n-000 is the newest.
      'created_at': DateTime.utc(2026, 12, 1)
          .subtract(Duration(minutes: i))
          .toIso8601String(),
    };

void main() {
  late _Server server;
  late _Realtime realtime;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    realtime = _Realtime();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      realtimeClientOptions: RealtimeClientOptions(transport: realtime.connect),
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  setUp(() async {
    // Some tests sign coach B in or sign out; each starts as the coach.
    if (Supabase.instance.client.auth.currentUser?.id != _uid) {
      await Supabase.instance.client.auth.recoverSession(_session());
    }
    server
      ..window.clear()
      ..windowB.clear()
      ..unreadTotal = 0
      ..unreadTotalB = 0
      ..countFails = false
      ..countQueries.clear();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// The app's providers; [user], when given, is who is signed in (the
  /// screen's `currentUserProvider` follows the auth stream the same way).
  ProviderContainer app({StateProvider<User?>? user}) {
    final c = ProviderContainer(overrides: [
      if (user == null)
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser)
      else
        currentUserProvider.overrideWith((ref) => ref.watch(user)),
    ]);
    c.listen(coachNotificationsProvider, (_, __) {});
    c.listen(unreadNotificationCountProvider, (_, __) {});
    c.listen(unreadNotificationCheckFailedProvider, (_, __) {});
    return c;
  }

  Future<void> settle(WidgetTester tester,
      [Duration d = const Duration(milliseconds: 200)]) async {
    await tester.pump(d);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
  }

  Future<void> done(WidgetTester tester, ProviderContainer c) async {
    c.dispose();
    await tester.pump(const Duration(seconds: 1));
    await Supabase.instance.client.removeAllChannels();
    await Supabase.instance.client.realtime.disconnect();
    await tester.pump(const Duration(minutes: 2));
  }

  /// A full window: the newest [coachNotificationsShown], the first [unread]
  /// of them unread.
  void fullWindow({int unread = 0}) {
    for (var i = 0; i < coachNotificationsShown; i++) {
      server.window.add(_notification(i, read: i >= unread));
    }
  }

  testWidgets(
      'the newest 50 all read, 3 older unread: the bell counts 3, not 0',
      (tester) async {
    fullWindow();
    server.unreadTotal = 3;
    final c = app();
    try {
      await settle(tester);
      expect(c.read(coachNotificationsProvider).requireValue,
          hasLength(coachNotificationsShown),
          reason: 'premise: the live window is full');
      expect(c.read(unreadNotificationCountProvider), 3,
          reason: 'THE defect: only the window was counted, so 3 unread '
              'notifications showed no badge');
      expect(c.read(unreadNotificationCheckFailedProvider), isFalse);
      expect(server.countQueries, isNotEmpty);
      final q = server.countQueries.last;
      expect(q['recipient_id'], 'eq.$_uid', reason: "the coach's own");
      expect(q['read'], 'eq.false', reason: 'unread only');
      expect(reported, isEmpty);
    } finally {
      await done(tester, c);
    }
  });

  testWidgets(
      '2 unread in a full window and 10 in all: the bell counts 10, not 2',
      (tester) async {
    fullWindow(unread: 2);
    server.unreadTotal = 10;
    final c = app();
    try {
      await settle(tester);
      expect(c.read(unreadNotificationCountProvider), 10,
          reason: "THE defect: the window's 2");
    } finally {
      await done(tester, c);
    }
  });

  testWidgets('the count is read again when the live list changes',
      (tester) async {
    fullWindow();
    server.unreadTotal = 3;
    final c = app();
    try {
      await settle(tester);
      expect(c.read(unreadNotificationCountProvider), 3);
      final before = server.countQueries.length;
      server.unreadTotal = 4;
      realtime.insert(_notification(-1));
      await settle(tester);
      expect(server.countQueries.length, greaterThan(before),
          reason: 'a change to the list re-reads the count');
      expect(c.read(unreadNotificationCountProvider), 4);
    } finally {
      await done(tester, c);
    }
  });

  // ── Controls ──────────────────────────────────────────────────────────────

  testWidgets(
      'control: a window that is not full holds every notification; its own '
      'count is used and nothing more is read', (tester) async {
    for (var i = 0; i < 10; i++) {
      server.window.add(_notification(i, read: i >= 2));
    }
    server.unreadTotal = 99; // never asked
    final c = app();
    try {
      await settle(tester);
      expect(c.read(unreadNotificationCountProvider), 2);
      expect(server.countQueries, isEmpty);
      expect(reported, isEmpty);
    } finally {
      await done(tester, c);
    }
  });

  testWidgets(
      "control: a count that cannot be read is reported, and the window's "
      'count is shown, as before', (tester) async {
    fullWindow(unread: 2);
    server.countFails = true;
    final c = app();
    try {
      await settle(tester);
      expect(server.countQueries, isNotEmpty, reason: 'premise: it was asked');
      expect(c.read(unreadNotificationCountProvider), 2);
      expect(c.read(unreadNotificationCheckFailedProvider), isFalse,
          reason: "the list itself was read: not 'couldn't check'");
      expect(reported.map((f) => f.origin),
          contains('coachUnreadNotificationCount'));
      // REVIEW_W3 F2: recorded once for the one failed read, not more.
      expect(server.countQueries, hasLength(1), reason: 'premise: one read');
      expect(reported.where((f) => f.origin == 'coachUnreadNotificationCount'),
          hasLength(1));
    } finally {
      await done(tester, c);
    }
  });

  // ── REVIEW_W3 F1 / F2 ─────────────────────────────────────────────────────

  testWidgets(
      '"9+", then all marked read and the re-count fails: the window\'s count '
      '(none), not the last count', (tester) async {
    fullWindow(unread: 1);
    server.unreadTotal = 12;
    final c = app();
    try {
      await settle(tester);
      expect(c.read(unreadNotificationCountProvider), 12,
          reason: 'premise: the bell says "9+"');
      final asked = server.countQueries.length;
      server.countFails = true;
      // Mark all read: the one unread in the window (and, on the server, the
      // 11 older ones) read.
      realtime.update(_notification(0, read: true));
      await settle(tester);
      expect(
          c
              .read(coachNotificationsProvider)
              .requireValue
              .where((n) => n['read'] == false),
          isEmpty,
          reason: 'premise: the window shows all read');
      expect(server.countQueries, hasLength(asked + 1),
          reason: 'premise: re-counted once, and that failed');
      expect(c.read(unreadNotificationCountProvider), 0,
          reason: 'THE defect (F1): the last count, 12 ("9+"), stayed on the '
              'bell with nothing unread');
      expect(c.read(unreadNotificationCheckFailedProvider), isFalse);
      expect(reported.where((f) => f.origin == 'coachUnreadNotificationCount'),
          hasLength(1),
          reason: 'the failed re-count is recorded once');
    } finally {
      await done(tester, c);
    }
  });

  testWidgets('control: the next re-count that works shows the count again',
      (tester) async {
    fullWindow(unread: 1);
    server.unreadTotal = 12;
    final c = app();
    try {
      await settle(tester);
      server.countFails = true;
      realtime.update(_notification(0, read: true));
      await settle(tester);
      server
        ..countFails = false
        ..unreadTotal = 11;
      realtime.insert(_notification(-1, read: true));
      await settle(tester);
      expect(c.read(unreadNotificationCountProvider), 11);
    } finally {
      await done(tester, c);
    }
  });

  for (final (what, signIn) in [
    ('coach B signs in', true),
    ('the coach signs out', false),
  ]) {
    testWidgets(
        "account change ($what): nothing more is asked for coach A, and A's "
        'count is never shown', (tester) async {
      fullWindow(unread: 2);
      server.unreadTotal = 12;
      // B's window is not full: B's own count is the window's, nothing asked.
      for (var i = 0; i < 10; i++) {
        server.windowB.add(_notification(i, read: i >= 1, to: _uidB));
      }
      server.unreadTotalB = 99;
      final user = StateProvider<User?>(
          (_) => Supabase.instance.client.auth.currentUser);
      final c = app(user: user);
      final seen = <int?>[];
      try {
        await settle(tester);
        expect(c.read(unreadNotificationCountProvider), 12,
            reason: "premise: coach A's count");
        final asked = server.countQueries.length;
        c.listen(unreadNotificationCountProvider, (_, v) => seen.add(v));
        final auth = Supabase.instance.client.auth;
        await tester.runAsync(() => signIn
            ? auth.recoverSession(_session(_uidB))
            : auth.signOut(scope: SignOutScope.local));
        c.read(user.notifier).state = auth.currentUser;
        await settle(tester);
        await settle(tester);
        expect(server.countQueries.skip(asked), isEmpty,
            reason: 'nothing is counted after the change: not for A, and '
                "B's window is not full");
        // M25 · FIX6 · TIA-10: the bell did change (so the check above is
        // not over an empty list), and where it ends is pinned for the
        // sign-out too: no number of anyone's.
        expect(seen, isNotEmpty,
            reason: 'premise: the bell changed after the account change');
        expect(seen, isNot(contains(12)),
            reason: "coach A's count was shown after the change");
        if (signIn) {
          expect(c.read(unreadNotificationCountProvider), 1,
              reason: "coach B's own window");
        } else {
          expect(c.read(unreadNotificationCountProvider), anyOf(isNull, 0),
              reason: 'signed out: no count of anyone (A had 12, 2 listed)');
        }
        expect(
            reported.where((f) => f.origin == 'coachUnreadNotificationCount'),
            isEmpty);
      } finally {
        await done(tester, c);
      }
    });
  }
}
