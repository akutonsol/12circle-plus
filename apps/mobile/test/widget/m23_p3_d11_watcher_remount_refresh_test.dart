import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/notifications/notification_watcher.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/workout/data/models/workout_model.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

// Mission 23 · P3 · D-11: the refresh a notification triggers was lost for
// whatever arrived while the watcher was not mounted.
//
// NotificationWatcher is mounted by AppShell, and `/payment-success` and
// `/intake` are outside the ShellRoute: going there unmounts it, and coming
// back mounts a new one. Its "seen" set and "primed" flag lived in that State,
// so the new one primed again on its first read and treated everything in it
// as history: a `request_approved` that landed meanwhile never re-read the
// client's coach or plan, and Home kept the old answer until a restart.
//
// The watcher now keeps what it has seen per signed-in account, in the
// account's provider container (one per account generation, AccountScope), so
// a remount refreshes for rows it has not seen. Refresh only: what arrived
// while it was away raises no browser notification.
//
// The real watcher and the real realtime client, against a fake PostgREST and
// a fake realtime socket (the harness of notification_watcher_recovers_test,
// copied: shared support is not modified).
//
// HOW TO SEE IT FAIL: run against the worktree's notification_watcher.dart
// from before this change (logs/D-11_before.log).

const _uid = '00000000-0000-4000-8000-0000000d0110';

/// A second account, for F5 (A then B in the same provider container).
const _uidB = '00000000-0000-4000-8000-0000000d011b';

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

/// A session for [uid] (the token is never verified client-side).
String _session(String uid) => jsonEncode({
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

/// Signs [uid] in on the real auth stream.
Future<void> _signInAs(String uid) =>
    Supabase.instance.client.auth.recoverSession(_session(uid));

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

/// PostgREST: the asked-for recipient's notifications, or a failure.
class _Server extends http.BaseClient {
  bool notificationsFail = false;
  int notificationReads = 0;
  final rows = <Map<String, Object?>>[];

  /// Notification reads by the `recipient_id` asked for (F5).
  final readsFor = <String, int>{};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/notifications')) {
      notificationReads++;
      final filter = request.url.queryParameters['recipient_id'];
      final who = filter != null && filter.startsWith('eq.')
          ? filter.substring(3)
          : null;
      if (who != null) readsFor[who] = (readsFor[who] ?? 0) + 1;
      if (notificationsFail) return _json({'message': 'offline'}, 500, request);
      return _json([
        for (final r in rows)
          if (who == null || r['recipient_id'] == who) r
      ], 200, request);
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
  void insert(Map<String, Object?> record) {
    for (final e in joined.entries) {
      _send({
        'topic': e.key,
        'event': 'postgres_changes',
        'payload': {
          'ids': [for (final f in e.value) f['id']],
          'data': {
            'type': 'INSERT',
            'schema': 'public',
            'table': 'notifications',
            'commit_timestamp': '2026-11-12T10:00:00Z',
            'columns': [
              for (final k in record.keys) {'name': k, 'type': 'text'},
            ],
            'record': record,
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

Map<String, Object?> _notification(String id, String type,
        [String recipient = _uid]) =>
    {
      'id': id,
      'recipient_id': recipient,
      'type': type,
      'title': 'Your coach assigned you a program',
      'body': '',
      'read': false,
      'created_at': '2026-11-12T10:00:00Z',
    };

void main() {
  late _Server server;
  late _Realtime realtime;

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
    if (Supabase.instance.client.auth.currentUser?.id != _uid) {
      await _signInAs(_uid);
    }
    server
      ..notificationsFail = false
      ..notificationReads = 0
      ..rows.clear()
      ..readsFor.clear();
  });

  /// One provider container for the whole test (one account generation). The
  /// watcher is mounted while [shell] is true — the shell's routes — and not
  /// while it is false (`/payment-success`). What the client's Home reads stays
  /// watched throughout, so each re-read is counted.
  late ValueNotifier<bool> shell;
  late int programReads;
  late int planReads;

  Future<void> mount(WidgetTester tester) async {
    shell = ValueNotifier(true);
    programReads = 0;
    planReads = 0;
    await tester.pumpWidget(ProviderScope(
      overrides: [
        assignedWorkoutsProvider.overrideWith((ref) async {
          programReads++;
          return const <Workout>[];
        }),
        clientPlanProvider.overrideWith((ref) async {
          planReads++;
          return ClientPlan.free;
        }),
      ],
      child: MaterialApp(
        home: Consumer(builder: (_, ref, __) {
          ref.watch(assignedWorkoutsProvider);
          ref.watch(clientPlanProvider);
          return ValueListenableBuilder<bool>(
            valueListenable: shell,
            builder: (_, inShell, __) => inShell
                ? const NotificationWatcher(child: SizedBox())
                : const SizedBox(),
          );
        }),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 100));
  }

  /// Lets a read or a pushed change reach the watcher, and the invalidated
  /// reads run.
  Future<void> deliver(WidgetTester tester) async {
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// Leaves the shell: the watcher is unmounted, and its channel left.
  Future<void> leaveShell(WidgetTester tester) async {
    shell.value = false;
    await deliver(tester);
  }

  /// Back in the shell: a new watcher, which reads the notifications again.
  Future<void> backToShell(WidgetTester tester) async {
    final reads = server.notificationReads;
    shell.value = true;
    await deliver(tester);
    expect(server.notificationReads, reads + 1,
        reason: 'premise: the new watcher read the notifications');
  }

  /// Unmounts, leaves the channels and lets every timer run out.
  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
    await Supabase.instance.client.removeAllChannels();
    await Supabase.instance.client.realtime.disconnect();
    await tester.pump(const Duration(minutes: 2));
  }

  testWidgets(
      'approved while outside the shell: back in it, the coach and '
      'plan are re-read', (tester) async {
    try {
      server.rows.add(_notification('n-old', 'program_assigned'));
      await mount(tester);
      final programs = programReads;
      await leaveShell(tester);

      // The coach approves the request while the client is on
      // /payment-success.
      server.rows.add(_notification('n-approved', 'request_approved'));
      final plans = planReads;
      await backToShell(tester);

      expect(planReads - plans, 1,
          reason: 'THE defect: the remounted watcher took the approval for '
              'history, and the plan was never re-read');
      expect(programReads, programs,
          reason: 'what the account had already seen is not replayed');
    } finally {
      await unmount(tester);
    }
  });

  testWidgets('after the remount, a new one refreshes once, as before',
      (tester) async {
    try {
      await mount(tester);
      await leaveShell(tester);
      await backToShell(tester);
      final before = programReads;
      realtime.insert(_notification('n-live', 'program_assigned'));
      await deliver(tester);
      expect(programReads - before, 1);
    } finally {
      await unmount(tester);
    }
  });

  // F5 (review of D-11): what the watcher has seen belongs to ONE account. A
  // container that outlives a switch (no AccountScope remount here) must not
  // carry A's seen set and primed flag over to B: B's first read is B's
  // history, primed, not replayed as new.
  testWidgets("A, then B: B's first read is B's history, whatever A saw",
      (tester) async {
    try {
      server.rows.add(_notification('n-a', 'request_approved'));
      server.rows.add(_notification('n-b-old', 'program_assigned', _uidB));
      await mount(tester);
      expect(server.readsFor[_uid], 1, reason: "premise: A's watcher read");
      final programs = programReads;
      final plans = planReads;

      await tester.runAsync(() => _signInAs(_uidB));
      await deliver(tester);
      expect(server.readsFor[_uidB], 1,
          reason: "premise: the watcher followed B and read B's notifications");
      expect(programReads, programs,
          reason: "B's history was replayed as new: A's seen set and primed "
              'flag were kept for B');
      expect(planReads, plans);

      // B is primed by B's own read: a new one refreshes, once.
      realtime.insert(_notification('n-b-live', 'program_assigned', _uidB));
      await deliver(tester);
      expect(programReads, programs + 1);
    } finally {
      await unmount(tester);
      await _signInAs(_uid);
    }
  });

  // ── Controls ──────────────────────────────────────────────────────────────

  testWidgets('control: history is still not replayed on the first mount',
      (tester) async {
    try {
      server.rows.add(_notification('n-old', 'program_assigned'));
      server.rows.add(_notification('n-old-2', 'request_approved'));
      await mount(tester);
      final programs = programReads;
      final plans = planReads;
      await deliver(tester);
      await tester.pump(const Duration(seconds: 5));
      expect(programReads, programs);
      expect(planReads, plans);
    } finally {
      await unmount(tester);
    }
  });

  testWidgets('control: a remount with nothing new refreshes nothing',
      (tester) async {
    try {
      server.rows.add(_notification('n-old', 'program_assigned'));
      await mount(tester);
      final programs = programReads;
      final plans = planReads;
      await leaveShell(tester);
      await backToShell(tester);
      expect(programReads, programs);
      expect(planReads, plans);
    } finally {
      await unmount(tester);
    }
  });
}
