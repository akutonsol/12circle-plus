import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../support/pump_until.dart';
import '../support/two_coach_postgrest.dart';
import '../support/two_member_postgrest.dart' show TwoMemberPostgrest;

// Mission 32 · LA-1 · item 3 (sweep_qa finding 3, class M27R B4-F4): an
// accepted client dropped out of both lists after a lost answer.
//
// `approveRequest`'s update to `status: 'active'` commits, then the answer is
// lost (`http.ClientException`). The dashboard's catch re-read only
// `pendingRequestsProvider`, so the request left Pending, but
// `coachClientsProvider` (never disposed; Clients, Weekly Review and Copilot
// share it) kept the roster from before: the client was in neither list.
// Now a lost answer re-reads the roster too, as a success does. What the
// coach is told is unchanged, and a refusal the server answered re-reads
// Pending only, as today.
//
// MOCKED: support/two_coach_postgrest.dart (the REAL dashboard and service;
// coach A only), with the PATCH committing before its answer is lost.
// HOW TO SEE IT FAIL: coach_dashboard_screen.dart at 39be922 (log
// eng_la1_3_before.*).

class _Socket implements WebSocketChannel {
  final _toClient = StreamController<String>();
  @override
  Stream<dynamic> get stream => _toClient.stream;
  @override
  WebSocketSink get sink => _Sink(_toClient);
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

class _Sink implements WebSocketSink {
  final StreamController<String> toClient;
  _Sink(this.toClient);
  @override
  void add(dynamic raw) {
    final msg = jsonDecode(raw as String) as Map<String, dynamic>;
    final event = msg['event'];
    Map<String, dynamic> response = {};
    if (event == 'phx_join') {
      final config = (msg['payload'] as Map)['config'] as Map;
      response = {
        'postgres_changes': [
          for (final (i, f) in (config['postgres_changes'] as List).indexed)
            {...(f as Map<String, dynamic>), 'id': 100 + i},
        ]
      };
    } else if (event != 'heartbeat' && event != 'phx_leave') {
      return;
    }
    if (toClient.isClosed) return;
    toClient.add(jsonEncode({
      'topic': msg['topic'],
      'event': 'phx_reply',
      'payload': {'status': 'ok', 'response': response},
      'ref': msg['ref'],
    }));
  }

  @override
  Future<void> close([int? closeCode, String? closeReason]) => toClient.close();
  @override
  Future<void> get done => Completer<void>().future;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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

enum _Patch { ok, lostAfterCommit, lostBeforeCommit }

/// The accept's PATCH commits when [patch] says so: the relationship turns
/// active and the prospect's profile becomes readable (RLS: an ACTIVE
/// client's), and with [_Patch.lostAfterCommit] the answer is then lost.
class _Server extends TwoCoachPostgrest {
  _Patch acceptWrite = _Patch.ok;

  /// Roster reads (`status=eq.active`) by coach A.
  int rosterReads = 0;

  @override
  void reset() {
    super.reset();
    acceptWrite = _Patch.ok;
    rosterReads = 0;
  }

  void _commit() {
    for (final r in data['coach_client_relationships']![memberA]!) {
      if (r['id'] == 'rel-p') r['status'] = 'active';
    }
    data['user_profiles']![memberA]!.add({
      'id': 'cl-p',
      'first_name': 'Petra',
      'last_name': 'Quill',
      'role': 'client',
    });
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.startsWith('/auth/v1/')) return super.send(request);
    final who = TwoMemberPostgrest.who(request);
    final rels = path.endsWith('/coach_client_relationships');
    if (rels &&
        request.method == 'GET' &&
        who == memberA &&
        request.url.queryParameters['status'] == 'eq.active') {
      rosterReads++;
    }
    if (rels && request.method == 'PATCH' && who == memberA) {
      final key = 'PATCH coach_client_relationships:$memberA';
      if (fails.contains(key)) return super.send(request);
      switch (acceptWrite) {
        case _Patch.lostBeforeCommit:
          calls.add(key);
          throw http.ClientException('Connection refused', request.url);
        case _Patch.lostAfterCommit:
          final answer = await super.send(request);
          _commit();
          await answer.stream.drain<void>();
          throw http.ClientException(
              'Connection closed before full header was received',
              request.url);
        case _Patch.ok:
          final answer = await super.send(request);
          _commit();
          return answer;
      }
    }
    return super.send(request);
  }
}

void main() {
  late _Server server;
  late ProviderContainer c;
  late GoRouter router;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      realtimeClientOptions: RealtimeClientOptions(
          transport: (String url, Map<String, String> headers) => _Socket()),
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server
      ..seed('coach_client_relationships', memberA, [
        {'client_id': 'cl-a', 'status': 'active'},
        {'client_id': 'cl-p', 'id': 'rel-p', 'status': 'pending'},
      ])
      ..seed('user_profiles', memberA, [
        {
          'id': 'cl-a',
          'first_name': 'Alma',
          'last_name': 'Stone',
          'role': 'client',
        }
      ])
      ..seed('public_profiles', memberA, [
        {'id': 'cl-p', 'first_name': 'Petra', 'last_name': 'Quill'}
      ]);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  bool seen(Finder f) => f.evaluate().isNotEmpty;

  Future<void> frames(WidgetTester tester, [int n = 6]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// The dashboard on Requests, with Petra's request pending.
  Future<void> show(WidgetTester tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 3000);
    addTearDown(tester.view.reset);
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      currentUserProfileProvider.overrideWith((ref) async => null),
      currentUserDisplayNameProvider.overrideWithValue('Coach'),
      coachNotificationsProvider.overrideWith((ref) => Stream.value(const [])),
      coachSubmittedCheckinsProvider.overrideWith((ref) async => const []),
      coachLeaderboardProvider.overrideWith((ref) async => const []),
      coachTriageSignalsProvider.overrideWith((ref) async => const []),
    ]);
    router = GoRouter(initialLocation: '/', routes: [
      GoRoute(path: '/', builder: (_, __) => const CoachDashboardScreen()),
    ]);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: c, child: MaterialApp.router(routerConfig: router)));
    await pumpUntil(tester, () => seen(find.text('Alma Stone')),
        what: "A's roster");
    await frames(tester);
    await tester.tap(find.text('Requests ●').first);
    await frames(tester);
    await pumpUntil(tester, () => seen(find.text('Accept')), what: 'Accept');
    await frames(tester);
  }

  Future<void> unmount(WidgetTester tester) async {
    await frames(tester);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
    router.dispose();
    await tester.pump(const Duration(seconds: 5));
  }

  /// The roster the dashboard holds (Clients, Weekly Review, Copilot).
  List<String> roster() => [
        for (final r in c.read(coachClientsProvider).valueOrNull ?? const [])
          '${r['id']}'
      ];

  Future<void> accept(WidgetTester tester) async {
    await tester.tap(find.text('Accept'));
    await frames(tester, 10);
  }

  testWidgets(
      'THE defect: the accept landed but its answer was lost; the roster is '
      'read again and holds the new client', (tester) async {
    await show(tester);
    expect(roster(), ['cl-a'], reason: 'premise: Petra is not a client yet');
    final before = server.rosterReads;
    server.acceptWrite =_Patch.lostAfterCommit;
    await accept(tester);
    expect(server.writesTo('coach_client_relationships'), hasLength(1),
        reason: 'premise: one accept was sent');
    expect(reported.map((f) => f.origin),
        contains('CoachDashboard._approveRequest'),
        reason: 'premise: recorded as failed (lost answer)');
    expect(reported.last.error, isA<http.ClientException>());
    expect(
        find.text("Couldn't accept the request — check your connection and "
            'try again.'),
        findsOneWidget,
        reason: 'unchanged: what the coach is told');
    expect(find.text('Client accepted!'), findsNothing);
    expect(server.rosterReads, before + 1,
        reason: 'THE defect (B4-F4 class): the roster was not read again');
    // M33 · PK-7 (survey D14; team/la1_qa_r1.out note 4): the exact list,
    // not containsAll: no duplicate or stray row after the re-read.
    expect(roster(), ['cl-a', 'cl-p'],
        reason: 'THE defect: the accepted client was in neither list');
    await tester.tap(find.text('Clients').first);
    await frames(tester);
    expect(find.text('Petra Quill'), findsWidgets,
        reason: 'the Clients tab shows the client the server holds');
    expect(tester.takeException(), isNull);
    await unmount(tester);
  });

  testWidgets(
      'control: a lost answer that did NOT land: the roster is read again and '
      'still holds only Alma', (tester) async {
    await show(tester);
    final before = server.rosterReads;
    server.acceptWrite =_Patch.lostBeforeCommit;
    await accept(tester);
    expect(server.rosterReads, before + 1);
    expect(roster(), ['cl-a'],
        reason: "the server's truth: never shown as a client");
    await unmount(tester);
  });

  testWidgets(
      'control: a refusal the server answered (500) re-reads Pending only, as '
      'today', (tester) async {
    await show(tester);
    final before = server.rosterReads;
    final pendingBefore =
        server.count('GET coach_client_relationships:$memberA');
    server.fails.add('PATCH coach_client_relationships:$memberA');
    await accept(tester);
    expect(server.writesTo('coach_client_relationships'), hasLength(1),
        reason: 'premise: one accept was sent');
    expect(reported.last.error, isA<PostgrestException>(),
        reason: 'premise: the server answered');
    expect(server.rosterReads, before,
        reason: 'a refusal changed nothing: the roster is not read again');
    expect(server.count('GET coach_client_relationships:$memberA'),
        greaterThan(pendingBefore),
        reason: 'as today: Pending is read again');
    expect(roster(), ['cl-a']);
    await unmount(tester);
  });

  testWidgets('control: an accept that is answered re-reads both, as before',
      (tester) async {
    await show(tester);
    final before = server.rosterReads;
    await accept(tester);
    expect(find.text('Client accepted!'), findsOneWidget);
    expect(server.rosterReads, before + 1);
    expect(roster(), ['cl-a', 'cl-p'], reason: 'the exact list (PK-7)');
    await unmount(tester);
  });
}
