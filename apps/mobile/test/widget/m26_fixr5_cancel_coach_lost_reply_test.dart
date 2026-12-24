import 'dart:convert';

import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/profile/presentation/profile_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 26 · FIXR5 · R4A-1: Profile's "Cancel Coach" said "Nothing was
// changed" when the server's reply was lost: the relationship may be ended, or
// the paid subscription set to end. It now splits as Manage Subscription's
// stop-coaching does (definitelyRefused), with its two sentences, and reads the
// plan and the coach list again when the outcome is unknown (owner, in chat,
// 2026-12-14).
//
// MOCKED: a fake server that applies nothing but answers 500 / 503 after the
// write reached it, a database refusal, or no matching row.
// HOW TO SEE IT FAIL: profile_screen.dart from
// cplus-run/mission26/impl/FIXR5/before/ (logs/FF_all.log).

const _uid = '00000000-0000-4000-8000-0000000c0ad6';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

/// The token is read, never verified client-side.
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

class _Server extends http.BaseClient {
  /// The client pays this coach (a `subscriptions` row).
  bool paid = false;

  /// What the end itself answers (the PATCH, or `cancel-subscription`).
  int status = 200;
  Object body = const [];

  int ends = 0;

  /// The first read (`subscriptions`) never gets an answer: nothing is sent.
  bool offline = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (offline && path.endsWith('/subscriptions')) {
      throw http.ClientException('offline', request.url);
    }
    if (paid && request.method == 'GET' && path.endsWith('/subscriptions')) {
      return _json([
        {'id': 'sub-1', 'current_period_end': '2027-01-01T00:00:00Z'}
      ], 200, request);
    }
    if (path.endsWith('/cancel-subscription') ||
        (request.method == 'PATCH' &&
            path.endsWith('/coach_client_relationships'))) {
      ends++;
      return _json(body, status, request);
    }
    return _json([], 200, request);
  }

  http.StreamedResponse _json(Object body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

const _coachA = {'id': 'coach-a', 'first_name': 'Avery', 'last_name': 'Stone'};
const _refused = 'Could not end coaching. Nothing was changed. Try again.';
const _unknown = "Couldn't confirm that coaching ended — check your coaches "
    'before trying again.';
const _noActive = 'No active coaching with this coach — nothing was changed.';

void main() {
  late _Server server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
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
      ..paid = false
      ..status = 200
      ..body = const []
      ..ends = 0
      ..offline = false;
  });

  var planReads = 0, coachReads = 0;

  Future<void> cancelFromCard(WidgetTester tester, {int sent = 1}) async {
    planReads = 0;
    coachReads = 0;
    final c = ProviderContainer(overrides: [
      assignedCoachProvider.overrideWith((ref) async => _coachA),
      clientRelationshipProvider.overrideWith((ref) async => null),
      clientPlanProvider.overrideWith((ref) async {
        planReads++;
        return ClientPlan.coachGuided;
      }),
      myCoachesProvider.overrideWith((ref) async {
        coachReads++;
        return const [];
      }),
    ]);
    addTearDown(c.dispose);
    c.listen(clientPlanProvider, (_, __) {});
    c.listen(myCoachesProvider, (_, __) {});

    await tester.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: MyCoachSection(onCoachCancelled: () {}),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect((planReads, coachReads), (1, 1), reason: 'premise');
    await tester.tap(find.text('Cancel Coach'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Not a good fit'));
    await tester.pump();
    await tester.tap(find.text('Cancel Coach').last);
    // Real time too: `functions.invoke` encodes its body on another isolate.
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    // postgrest tries an offline read again, after longer and longer waits.
    for (var i = 0; i < 12 && find.byType(SnackBar).evaluate().isEmpty; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pumpAndSettle();
    expect(server.ends, sent, reason: 'premise: how often the end was sent');
    expect(find.text('Coach Avery Stone'), findsOneWidget,
        reason: 'premise: the card is still there');
  }

  for (final paid in [false, true]) {
    for (final status in [500, 503]) {
      testWidgets(
          'THE defect: the reply to ${paid ? 'cancel-subscription' : 'the end'} '
          'is lost ($status): not said to have changed nothing, and the plan '
          'and coaches are read again', (tester) async {
        server
          ..paid = paid
          ..status = status
          ..body = const {'message': 'lost'};
        await cancelFromCard(tester);

        expect(find.text(_unknown), findsOneWidget,
            reason: 'THE defect (R4A-1): the outcome is not known');
        expect(find.text(_refused), findsNothing);
        expect((planReads, coachReads), (2, 2),
            reason: 'THE defect (R4A-1): the end may be stored');
      });
    }
  }

  testWidgets(
      'FIXR6: offline, so nothing was sent: said to have changed nothing, and '
      'nothing is read again', (tester) async {
    server.offline = true;
    await cancelFromCard(tester, sent: 0);

    expect(find.text(_refused), findsOneWidget,
        reason: 'THE defect (FIN-2): this outcome is known');
    expect(find.text(_unknown), findsNothing);
    expect((planReads, coachReads), (1, 1));
  });

  testWidgets(
      'control: the database refuses: nothing was changed, and the plan and '
      'coaches are not read again', (tester) async {
    server
      ..status = 403
      ..body = const {'code': '42501', 'message': 'permission denied'};
    await cancelFromCard(tester);

    expect(find.text(_refused), findsOneWidget);
    expect(find.text(_unknown), findsNothing);
    expect((planReads, coachReads), (1, 1));
  });

  testWidgets(
      'control: no row matched: the service says so, and the plan and coaches '
      'are not read again', (tester) async {
    await cancelFromCard(tester);

    expect(find.text(_noActive), findsOneWidget);
    expect(find.text(_unknown), findsNothing);
    expect((planReads, coachReads), (1, 1));
  });
}
