import 'dart:convert';

import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/payments/data/payment_service.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:circle_fitness/features/payments/presentation/manage_subscription_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/pump_until.dart';

// Mission 15, coach–client D3: after "Stop" on Manage Subscription, the rest
// of the app still showed the ended coach.
//
// _stopCoach refreshed this screen's own reads (myCoachesProvider,
// mySubscriptionsProvider, clientPlanProvider) but not assignedCoachProvider
// (Home's coach card, the coach-guided gates) or clientRelationshipProvider.
// Ending a coach from Profile (MyCoachSection.onCoachCancelled) and from
// Settings refreshes both. Riverpod keeps a read answer until it is
// invalidated, so the ended coach stayed "your coach" until the app restarted
// or a notification happened to refresh it.

const _uid = '00000000-0000-4000-8000-0000000005b5';
const _ended = 'Coaching ended. Your coach has been notified.';
const _failed = 'Could not end coaching. Nothing was changed. Try again.';
/// Owner decision 2: a paid coach continues to the end of the paid period.
const _continues = 'continues until';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

/// The token is read, never verified client-side.
String _jwt() {
  final exp = DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/ 1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({'sub': _uid, 'role': 'authenticated', 'exp': exp, 'aud': 'authenticated'})}.'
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

/// Answers like PostgREST: the client's subscriptions (or a failure), the
/// relationship update and the coach notification.
class _Server extends http.BaseClient {
  bool subscriptionsFail = false;
  bool paid = true;
  final writes = <String>[];
  /// Subscriptions cancel-subscription was asked to cancel.
  final cancelled = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (request.method != 'GET') writes.add('${request.method} $path');
    if (path.endsWith('/subscriptions')) {
      // As PostgREST fails (P0-FL-60a r4): with its code. A codeless 5xx is a
      // gateway's, which cannot say nothing changed (see
      // payment_failures_recorded_and_owned_test, "End coaching (unpaid)").
      if (subscriptionsFail) {
        return _json({'message': 'offline', 'code': 'XX000'}, 500, request);
      }
      return _json(_filtered([
        {'id': 'sub-m', 'user_id': _uid, 'kind': 'ai_guided', 'status': 'active', 'coach_id': null},
        if (paid) {'id': 'sub-c', 'user_id': _uid, 'kind': 'coach', 'coach_id': 'coach-a', 'status': 'active',
                    'current_period_end': '2026-12-01T00:00:00Z'},
      ], request.url.queryParameters), 200, request);
    }
    if (path.endsWith('/functions/v1/cancel-subscription')) {
      cancelled.add(jsonDecode(await request.finalize().bytesToString())['subscriptionId'] as String);
      return _json({'ok': true, 'endsAt': '2026-12-01T00:00:00Z'}, 200, request);
    }
    if (request.method == 'PATCH' && path.endsWith('/coach_client_relationships')) {
      // The update matched the active row (cancelCoach checks rows, P0-FL-1).
      return _json([{'id': 'rel-a'}], 200, request);
    }
    if (path.endsWith('/notifications')) return _json([], 201, request);
    final single =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    return _json(single ? {'first_name': 'Ana', 'last_name': 'Lee'} : [], 200,
        request);
  }

  http.StreamedResponse _json(Object body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

/// The real service, so the real subscriptions read reaches the server; only
/// the Stripe call is recorded instead of made.
class _Payments extends PaymentService {
  final cancelled = <String>[];
  @override
  Future<bool> cancelSubscription(String subscriptionRowId) async {
    cancelled.add(subscriptionRowId);
    return true;
  }
}

const _coach = {
  'coach_id': 'coach-a',
  'coach': {'first_name': 'Avery', 'last_name': 'Stone'},
};

/// PostgREST's `eq.` / `in.(…)` filters, applied to a list of rows.
List<Map<String, Object?>> _filtered(List<Map<String, Object?>> rows, Map<String, String> q) =>
    rows.where((r) => q.entries.every((e) {
          final v = e.value;
          if (v.startsWith('eq.')) return '${r[e.key]}' == v.substring(3);
          if (v.startsWith('in.(') && v.endsWith(')')) {
            return v.substring(4, v.length - 1).split(',')
                .map((x) => x.replaceAll('"', '')).contains('${r[e.key]}');
          }
          return true;
        })).toList();

void main() {
  late _Server server;
  late _Payments payments;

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

  late int coachReads;
  late int relationshipReads;

  setUp(() {
    server
      ..subscriptionsFail = false
      ..paid = false
      ..writes.clear()
      ..cancelled.clear();
    payments = _Payments();
    coachReads = 0;
    relationshipReads = 0;
  });

  /// Mounts the screen with Home's two coach reads alive (as they are while
  /// Home sits under this route), counting how often each is read.
  Future<ProviderContainer> open(WidgetTester tester) async {
    final container = ProviderContainer(overrides: [
      paymentServiceProvider.overrideWithValue(payments),
      clientPlanProvider.overrideWith((ref) async => ClientPlan.coachGuided),
      myCoachesProvider.overrideWith((ref) async => const [_coach]),
      assignedCoachProvider.overrideWith((ref) async {
        coachReads++;
        return {'id': 'coach-a', 'first_name': 'Avery'};
      }),
      clientRelationshipProvider.overrideWith((ref) async {
        relationshipReads++;
        return {'id': 'rel-a', 'coach_id': 'coach-a', 'status': 'active'};
      }),
    ]);
    addTearDown(container.dispose);
    container.listen(assignedCoachProvider, (_, __) {});
    container.listen(clientRelationshipProvider, (_, __) {});
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: ManageSubscriptionScreen()),
    ));
    await tester.pumpAndSettle();
    expect(coachReads, 1, reason: 'guard the premise: read once on open');
    expect(relationshipReads, 1);
    return container;
  }

  Future<void> tapStop(WidgetTester tester) async {
    await tester.scrollUntilVisible(find.text('Stop'), 200,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(find.text('Stop'));
    await tester.pumpAndSettle();
  }

  Future<void> confirm(WidgetTester tester) async {
    await tester.tap(find.text('Yes, stop'));
    await pumpUntil(tester, () => find.byType(SnackBar).evaluate().isNotEmpty,
        what: 'the Stop outcome (a SnackBar)');
    await tester.pumpAndSettle();
  }

  testWidgets('an unpaid coach ended: the coach and relationship are read again',
      (tester) async {
    await open(tester);
    await tapStop(tester);
    await confirm(tester);

    expect(server.writes, contains('PATCH /rest/v1/coach_client_relationships'),
        reason: 'guard the premise: the relationship was ended');
    expect(find.text(_ended), findsOneWidget);
    expect(coachReads, 2,
        reason: 'Home\'s coach card must not keep the coach who was just ended');
    expect(relationshipReads, 2);
  });

  testWidgets('a paid coach stopped: the coach and relationship are read again',
      (tester) async {
    server.paid = true;
    await open(tester);
    await tapStop(tester);
    await confirm(tester);

    expect(server.cancelled, ['sub-c'],
        reason: 'guard the premise: the paid path ran');
    expect(find.textContaining(_continues), findsOneWidget);
    expect(coachReads, 2,
        reason: 'what the server now says (coaching until the period ends) is '
            'read, not assumed');
    expect(relationshipReads, 2);
  });

  testWidgets('a refused end: the coach is still read again (what is true now)',
      (tester) async {
    server.subscriptionsFail = true;
    await open(tester);
    await tapStop(tester);
    await confirm(tester);

    expect(find.text(_failed), findsOneWidget,
        reason: 'guard the premise: nothing was ended');
    expect(coachReads, 2);
    expect(relationshipReads, 2);
  });

  testWidgets('control: "Keep coach" reads nothing again', (tester) async {
    await open(tester);
    await tapStop(tester);
    await tester.tap(find.text('Keep coach'));
    await tester.pumpAndSettle();

    expect(server.writes, isEmpty);
    expect(coachReads, 1);
    expect(relationshipReads, 1);
  });
}
