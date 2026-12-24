import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/profile/presentation/profile_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// J12 · Profile's "Cancel Coach" (P5 app-journey audit, P3).
//
//  * The card's Cancel Coach stayed live while the end was on its way: a
//    second confirmation sent a second end, which then said "No active
//    coaching" after the first had worked.
//  * The sheet sat under the keyboard: typing a reason covered the field and
//    both buttons.

const _uid = '00000000-0000-4000-8000-0000000c0ad5';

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

/// Records every relationship write's filters.
class _Server extends http.BaseClient {
  final patches = <Map<String, String>>[];
  bool failNext = false;
  /// When set, the relationship update waits for it (an end in flight).
  Completer<void>? hold;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method == 'PATCH' &&
        request.url.path.endsWith('/coach_client_relationships')) {
      if (failNext) {
        failNext = false;
        return _json({'message': 'boom'}, 500, request);
      }
      patches.add(request.url.queryParameters);
      await hold?.future;
      return _json([{'id': 'rel-a'}], 200, request);
    }
    return _json([], 200, request);
  }

  http.StreamedResponse _json(Object body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

const _coachA = {'id': 'coach-a', 'first_name': 'Avery', 'last_name': 'Stone'};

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
      ),
      debug: false,
    );
  });

  setUp(() {
    server.patches.clear();
    server.hold = null;
  });

  Future<ProviderContainer> show(WidgetTester tester) async {
    final c = ProviderContainer(overrides: [
      assignedCoachProvider.overrideWith((ref) async => _coachA),
      clientRelationshipProvider.overrideWith((ref) async => null),
      clientPlanProvider.overrideWith((ref) async => ClientPlan.coachGuided),
      myCoachesProvider.overrideWith((ref) async => const []),
    ]);
    addTearDown(c.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: MyCoachSection(onCoachCancelled: () {})),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Coach Avery Stone'), findsOneWidget, reason: 'premise');
    return c;
  }

  GestureDetector cardCancel(WidgetTester tester) => tester.widget<GestureDetector>(
      find.ancestor(of: find.text('Cancel Coach').first, matching: find.byType(GestureDetector)).first);

  testWidgets('while the end is on its way, Cancel Coach is not live and a '
      'second end is never sent', (tester) async {
    await show(tester);
    final hold = server.hold = Completer<void>();
    await tester.tap(find.text('Cancel Coach'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Not a good fit'));
    await tester.pump();
    await tester.tap(find.text('Cancel Coach').last);
    await tester.pumpAndSettle();
    expect(server.patches, hasLength(1), reason: 'premise: the end was sent');
    expect(find.text('Cancel Your Coach'), findsNothing, reason: 'premise: sheet closed');

    expect(cardCancel(tester).onTap, isNull,
        reason: 'THE defect: Cancel Coach was live while the end was on its way');
    await tester.tap(find.text('Cancel Coach'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.text('Cancel Your Coach'), findsNothing,
        reason: 'no second sheet while the first end is in flight');

    hold.complete();
    await tester.pumpAndSettle();
    expect(server.patches, hasLength(1));
    expect(find.textContaining('No active coaching'), findsNothing);
    expect(cardCancel(tester).onTap, isNotNull,
        reason: 'live again once the end has answered');
  });

  testWidgets('control: Keep Coach sends nothing and leaves Cancel Coach live',
      (tester) async {
    await show(tester);
    await tester.tap(find.text('Cancel Coach'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Keep Coach'));
    await tester.pumpAndSettle();
    expect(server.patches, isEmpty);
    expect(cardCancel(tester).onTap, isNotNull);
  });

  testWidgets('the sheet sits above the keyboard', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(375, 667);
    addTearDown(tester.view.reset);
    await show(tester);
    await tester.tap(find.text('Cancel Coach'));
    await tester.pumpAndSettle();
    // The keyboard opens (300 dp) for the reason field.
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    const keyboardTop = 667.0 - 300;
    for (final f in [find.byType(TextField), find.text('Cancel Coach').last, find.text('Keep Coach')]) {
      await tester.ensureVisible(f);
      await tester.pumpAndSettle();
      expect(tester.getRect(f).bottom, lessThanOrEqualTo(keyboardTop),
          reason: 'THE defect: $f was under the keyboard');
    }
    expect(tester.takeException(), isNull);
  });
}
