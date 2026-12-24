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

// Mission 25 · W2b · F and H: two more pins for the coach bell's count
// (M25 · PS-I4-08, coach_dashboard_screen.dart `unreadNotificationCountProvider`
// and `_coachUnreadCountProvider`), on the harness of
// m25_w3_ps08_coach_bell_unread_beyond_window_test.dart (copied, not shared:
// it is private to that file).
//
// F (REVIEW_W3b G1): W3's account-change cases gave coach B a window that is
// not full, so B's bell never read the count. Here coach B's 50-row window is
// full too, (1) with the bell reading throughout, and (2) with the bell not
// reading the count while B signs in (it shows the "couldn't check" dot in
// the number's place) while the live list is still read. Pinned: the count
// request carries B's token and asks for B's notifications, A's 12 is never
// shown, and B's bell ends on B's 30.
// NOT pinned, because it cannot be reached: the count's own `heldFor`. The
// count provider watches the signed-in account itself, so it is rebuilt at
// the change, while B's window is still being read, and answers an unmarked
// `const []` (Riverpod 2.6.1 flushes a dirty dependency before its dependent
// reads it). A's 12 is gone before B's window can arrive, with or without
// that `heldFor`; the mutant `no_heldFor_on_count` survives both cases
// (impl/W2b/notes.md, item F).
//
// H (REVIEW_W3b G4): the bell is never less than the window's own unread
// rows. A full window with 3 unread rows in it and a server count of 1 (a
// count that lags a newer change of the list) shows 3. W3's survivor mutant
// `ps08_no_max` (`counted ?? listed`) showed 1.
//
// Both pin behaviour already in the code (they pass on BASE). MOCKED.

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

  // ── F (REVIEW_W3b G1) ─────────────────────────────────────────────────────

  testWidgets(
      "F · coach B signs in and B's window is full too: B's count is asked "
      "as B, and A's 12 is never shown", (tester) async {
    fullWindow(unread: 2);
    server.unreadTotal = 12;
    // B's window is full: B's bell reads B's count.
    for (var i = 0; i < coachNotificationsShown; i++) {
      server.windowB.add(_notification(i, read: i >= 1, to: _uidB));
    }
    server.unreadTotalB = 30;
    final user =
        StateProvider<User?>((_) => Supabase.instance.client.auth.currentUser);
    final c = app(user: user);
    final seen = <int?>[];
    try {
      await settle(tester);
      expect(c.read(unreadNotificationCountProvider), 12,
          reason: "premise: coach A's count");
      final asked = server.countQueries.length;
      c.listen(unreadNotificationCountProvider, (_, v) => seen.add(v),
          fireImmediately: false);
      final auth = Supabase.instance.client.auth;
      await tester.runAsync(() => auth.recoverSession(_session(_uidB)));
      c.read(user.notifier).state = auth.currentUser;
      await settle(tester);
      await settle(tester);
      expect(
          c
              .read(coachNotificationsProvider)
              .requireValue
              .map((n) => n['recipient_id']),
          everyElement(_uidB),
          reason: "premise: B's window is the one held");
      expect(c.read(coachNotificationsProvider).requireValue,
          hasLength(coachNotificationsShown),
          reason: "premise: B's window is full");
      final after = server.countQueries.skip(asked).toList();
      expect(after, isNotEmpty, reason: "premise: B's count was asked");
      for (final q in after) {
        expect(q['who'], _uidB, reason: "the count is asked with B's token");
        expect(q['recipient_id'], 'eq.$_uidB',
            reason: "and for B's notifications");
      }
      expect(seen, isNot(contains(12)),
          reason: "coach A's count (12) was shown on coach B's bell: $seen");
      // M25 · FIX6 · M25-FIN-05: and nothing else of A's either. Every value
      // B's bell showed is B's: none yet (null), B's window's own unread (1)
      // or B's count (30). A's held WINDOW (2 unread) would show 2 if the
      // window were not held for the signed-in coach.
      expect(seen, isNotEmpty, reason: "premise: B's bell changed");
      expect(seen, everyElement(anyOf(isNull, 1, 30)),
          reason: "a value of coach A's was shown on coach B's bell: $seen");
      expect(c.read(unreadNotificationCountProvider), 30,
          reason: "coach B's own count");
      expect(reported.where((f) => f.origin == 'coachUnreadNotificationCount'),
          isEmpty);
    } finally {
      await done(tester, c);
    }
  });

  testWidgets(
      "F · B signs in while the bell is not reading the count (it shows the "
      "\"couldn't check\" dot in the number's place) and the live list is: "
      "when B's full window arrives, A's 12 is not shown", (tester) async {
    fullWindow(unread: 2);
    server.unreadTotal = 12;
    for (var i = 0; i < coachNotificationsShown; i++) {
      server.windowB.add(_notification(i, read: i >= 1, to: _uidB));
    }
    server.unreadTotalB = 30;
    final user =
        StateProvider<User?>((_) => Supabase.instance.client.auth.currentUser);
    // As app(), but the bell's count is listened only while it is shown.
    final c = ProviderContainer(overrides: [
      currentUserProvider.overrideWith((ref) => ref.watch(user)),
    ]);
    c.listen(coachNotificationsProvider, (_, __) {});
    c.listen(unreadNotificationCheckFailedProvider, (_, __) {});
    final bell = c.listen(unreadNotificationCountProvider, (_, __) {});
    final seen = <int?>[];
    try {
      await settle(tester);
      expect(bell.read(), 12, reason: "premise: coach A's count");
      final asked = server.countQueries.length;
      bell.close();

      final auth = Supabase.instance.client.auth;
      await tester.runAsync(() => auth.recoverSession(_session(_uidB)));
      c.read(user.notifier).state = auth.currentUser;
      await settle(tester);
      await settle(tester);
      final rows = c.read(coachNotificationsProvider).requireValue;
      expect(rows.map((n) => n['recipient_id']), everyElement(_uidB),
          reason: "premise: B's window has arrived");
      expect(rows, hasLength(coachNotificationsShown),
          reason: "premise: B's window is full");

      // The bell is shown again.
      c.listen(unreadNotificationCountProvider, (_, v) => seen.add(v),
          fireImmediately: true);
      await settle(tester);
      await settle(tester);
      expect(seen, isNot(contains(12)),
          reason: "coach A's count (12) was shown on coach B's bell: $seen");
      // M25 · FIX6 · M25-FIN-05: every value is B's (see test 1).
      expect(seen, everyElement(anyOf(isNull, 1, 30)),
          reason: "a value of coach A's was shown on coach B's bell: $seen");
      expect(seen.last, 30, reason: "coach B's own count");
      final after = server.countQueries.skip(asked).toList();
      expect(after, isNotEmpty, reason: "premise: B's count was asked");
      for (final q in after) {
        expect(q['who'], _uidB, reason: "the count is asked with B's token");
        expect(q['recipient_id'], 'eq.$_uidB');
      }
    } finally {
      await done(tester, c);
    }
  });

  // ── H (REVIEW_W3b G4) ─────────────────────────────────────────────────────

  testWidgets(
      'H · a full window with 3 unread in it and a server count of 1: the '
      "bell shows 3, never less than the window's own", (tester) async {
    fullWindow(unread: 3);
    server.unreadTotal = 1;
    final c = app();
    try {
      await settle(tester);
      expect(server.countQueries, isNotEmpty,
          reason: 'premise: the count was asked (the window is full)');
      expect(
          c
              .read(coachNotificationsProvider)
              .requireValue
              .where((n) => n['read'] == false),
          hasLength(3),
          reason: 'premise: 3 unread in the window');
      expect(c.read(unreadNotificationCountProvider), 3,
          reason: "the server's lagging count (1) was shown below the "
              "window's own 3 unread");
      expect(reported, isEmpty);
    } finally {
      await done(tester, c);
    }
  });

  testWidgets('H · control: a count above the window\'s own is the count',
      (tester) async {
    fullWindow(unread: 3);
    server.unreadTotal = 7;
    final c = app();
    try {
      await settle(tester);
      expect(c.read(unreadNotificationCountProvider), 7);
    } finally {
      await done(tester, c);
    }
  });
}
