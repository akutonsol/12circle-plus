import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../support/two_member_postgrest.dart' show memberA, signInAs;

/// R3-13 (lead, Phase 5). The program list's session status re-read on every
/// change to `workout_sessions` and `workout_set_logs` ANYWHERE (whole-table
/// realtime subscriptions), and then asked for each in-progress session's set
/// count one query at a time.
///
/// * `workout_set_logs` (read live only for the member's own sets) is followed
///   for the member's own INSERTs/UPDATEs (kOwnRowTickers). `workout_sessions`
///   stays whole-table: the coach dashboard reads clients' sessions with it.
/// * Its set counts come from one query, whatever the number of sessions.

final List<Map<String, dynamic>> _joins = [];

class _RecordingSocket implements WebSocketChannel {
  final _toClient = StreamController<String>();
  @override
  Stream<dynamic> get stream => _toClient.stream;
  @override
  late final WebSocketSink sink = _RecordingSink(_toClient);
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

class _RecordingSink implements WebSocketSink {
  _RecordingSink(this._toClient);
  final StreamController<String> _toClient;
  @override
  void add(dynamic data) {
    final m = jsonDecode(data as String) as Map<String, dynamic>;
    if (m['event'] == 'phx_join') _joins.add(m);
  }

  @override
  Future<void> close([int? closeCode, String? closeReason]) => _toClient.close();
  @override
  Future<void> get done => Completer<void>().future;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Backend extends http.BaseClient {
  int setLogReads = 0;
  int sessionReads = 0;

  http.StreamedResponse _reply(http.BaseRequest r, Object body) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.endsWith('/workout_sessions')) {
      sessionReads++;
      return _reply(request, [
        {'id': 's1', 'workout_id': 'w1', 'workout_title': 'Upper', 'status': 'in_progress',
         'started_at': '2026-12-03T10:00:00Z', 'completed_at': null},
        {'id': 's2', 'workout_id': 'w2', 'workout_title': 'Lower', 'status': 'in_progress',
         'started_at': '2026-12-02T10:00:00Z', 'completed_at': null},
      ]);
    }
    if (path.endsWith('/workout_set_logs')) {
      setLogReads++;
      final all = [
        {'id': 'l1', 'session_id': 's1'},
        {'id': 'l2', 'session_id': 's1'},
        {'id': 'l3', 'session_id': 's2'},
      ];
      final q = request.url.queryParameters['session_id'] ?? '';
      if (q.startsWith('eq.')) {
        return _reply(request,
            all.where((r) => r['session_id'] == q.substring(3)).toList());
      }
      return _reply(request, all);
    }
    return _reply(request, []);
  }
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

late _Backend _backend;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    _backend = _Backend();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _backend,
      realtimeClientOptions:
          RealtimeClientOptions(transport: (_, __) => _RecordingSocket()),
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
    await signInAs(memberA);
  });

  Future<Map<String, Map<String, dynamic>>> read() async {
    final c = ProviderContainer(overrides: [
      currentUserProvider
          .overrideWithValue(Supabase.instance.client.auth.currentUser),
    ]);
    addTearDown(c.dispose);
    c.listen(programSessionStatusProvider, (_, __) {});
    final out = await c.read(programSessionStatusProvider.future);
    // Let the channels send their joins.
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return out;
  }

  test('set counts are read in one query, and stay right', () async {
    _backend
      ..setLogReads = 0
      ..sessionReads = 0;
    final status = await read();
    expect(status['w1']?['logged_sets'], 2);
    expect(status['w2']?['logged_sets'], 1);
    // Per computation of the status (the tickers' first values recompute it).
    expect(_backend.sessionReads, greaterThan(0));
    expect(_backend.setLogReads, _backend.sessionReads,
        reason: 'one set-log query per in-progress session');
  });

  test('own set logs only; sessions still whole-table', () async {
    _joins.clear();
    await read();
    final changes = [
      for (final j in _joins)
        ...(((j['payload'] as Map)['config'] as Map)['postgres_changes'] as List)
            .cast<Map>(),
    ];
    final logs = changes.where((c) => c['table'] == 'workout_set_logs').toList();
    expect(logs, isNotEmpty, reason: 'no set-log subscription was joined');
    for (final c in logs) {
      if (c['event'] == 'DELETE') continue;
      expect(c['filter'], 'user_id=eq.$memberA',
          reason: 'workout_set_logs ${c['event']} follows the whole table');
    }
    expect(logs.map((c) => c['event']), containsAll(['INSERT', 'UPDATE', 'DELETE']));
    final sessions = changes.where((c) => c['table'] == 'workout_sessions');
    expect(sessions.map((c) => c['filter']), everyElement(isNull),
        reason: 'the coach dashboard follows clients\' sessions');
  });
}
