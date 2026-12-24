import 'dart:ui' show Tristate;
import 'dart:convert';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/settings/presentation/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// M18 · Settings › Coaching Mode, Apply tapped twice. `_saving` (which
// takes Apply away) is set only once the coaches have been read, and, with
// a coach, once "End coaching" is answered. A second tap meanwhile started a
// second apply: two "End coaching with …?" dialogs, one over the other, or
// the mode written twice. One apply now runs at a time.
//
// The harness is mode_switch_needs_coach_answer_test's (the real Settings
// screen and services over a fake PostgREST). HOW TO SEE IT FAIL: restore
// settings_screen.dart from cplus-run/mission18/before_copies/coaching_double_tap/.

const _uid = '00000000-0000-4000-8000-00000000d0de';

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

/// Answers like PostgREST for a client who is Coach-Guided with one active
/// coach, unless told the relationships read or the cancellation fails.
class _Server extends http.BaseClient {
  bool relationshipsReadFails = false;
  bool cancelFails = false;
  bool hasCoach = true;
  final writes = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final body = request is http.Request ? request.body : '';
    if (request.method != 'GET') writes.add('${request.method} $path $body');
    if (path.endsWith('/coach_client_relationships')) {
      if (request.method == 'GET') {
        if (relationshipsReadFails) {
          return _json({'message': 'offline'}, 500, request);
        }
        return _json([
          if (hasCoach)
            {'id': 'rel-1', 'coach_id': 'coach-a', 'status': 'active'},
        ], 200, request);
      }
      if (cancelFails) return _json({'message': 'offline'}, 500, request);
      // The update matched the active row (cancelCoach checks rows, P0-FL-1).
      return _json([
        {'id': 'rel-1'}
      ], 200, request);
    }
    if (path.endsWith('/public_profiles')) {
      return _json([
        {'id': 'coach-a', 'first_name': 'Avery', 'last_name': 'Stone'},
      ], 200, request);
    }
    if (path.endsWith('/user_profiles') && request.method == 'PATCH') {
      return _json([
        {'id': _uid}
      ], 200, request);
    }
    final single =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    if (path.endsWith('/user_profiles')) {
      const me = {
        'coaching_mode': 'coach_guided',
        'first_name': 'Ana',
        'last_name': 'Lee'
      };
      return _json(single ? me : [me], 200, request);
    }
    return _json(single ? {} : [], 200, request);
  }

  http.StreamedResponse _json(Object body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});

  /// Writes that changed the coaching mode.
  List<String> get modeWrites =>
      writes.where((w) => w.contains('coaching_mode')).toList();

  /// Writes that ended a coaching relationship.
  List<String> get cancellations => writes
      .where((w) =>
          w.startsWith('PATCH') && w.contains('coach_client_relationships'))
      .toList();
}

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
    server
      ..relationshipsReadFails = false
      ..cancelFails = false
      ..hasCoach = true
      ..writes.clear();
  });

  /// Opens Settings › Coaching Mode, picks Self Guided and taps Apply
  /// [taps] times with no frame between them.
  Future<void> applySelfGuided(WidgetTester tester, {int taps = 2}) async {
    await tester.binding.setSurfaceSize(const Size(500, 3000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider.overrideWith((ref) async => {
              'id': _uid,
              'role': 'client',
              'first_name': 'Ana',
              'last_name': 'Lee'
            }),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.coachGuided),
      ],
      child: const MaterialApp(home: SettingsScreen()),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Coach Guided'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Self Guided'));
    await tester.pumpAndSettle();
    for (var i = 0; i < taps; i++) {
      await tester.tap(find.text('Apply'), warnIfMissed: false);
    }
    await tester.pumpAndSettle();
  }

  testWidgets('no coach: two taps of Apply write the mode once',
      (tester) async {
    server.hasCoach = false;
    await applySelfGuided(tester);
    expect(server.modeWrites, hasLength(1),
        reason: 'THE defect: the second tap wrote the mode again');
    expect(find.text('Could not save coaching mode.'), findsNothing);
  });

  testWidgets('with a coach: two taps ask "End coaching" once', (tester) async {
    await applySelfGuided(tester);
    expect(find.text('End coaching with Coach Avery Stone?'), findsOneWidget,
        reason: 'THE defect: a second dialog over the first');
    await tester.tap(find.text('End & switch'));
    await tester.pumpAndSettle();
    expect(find.text('End coaching with Coach Avery Stone?'), findsNothing);
    expect(server.cancellations, hasLength(1));
    expect(server.modeWrites, hasLength(1));
  });

  testWidgets('SA-3: the mode options are buttons and say which is chosen',
      (tester) async {
    final h = tester.ensureSemantics();
    await applySelfGuided(tester, taps: 0); // the sheet open, Self picked
    SemanticsData option(String name) =>
        tester.getSemantics(find.text(name).last).getSemanticsData();
    expect(option('Self Guided').flagsCollection.isButton, isTrue,
        reason: 'THE defect: no button role');
    expect(option('Self Guided').flagsCollection.isSelected, Tristate.isTrue,
        reason: 'THE defect: the choice was shown by colour and a tick only');
    expect(option('Coach Guided').flagsCollection.isSelected,
        isNot(Tristate.none));
    expect(option('Coach Guided').flagsCollection.isSelected, Tristate.isFalse);
    h.dispose();
  });

  testWidgets(
      'a change made while Apply runs does not change what is applied '
      '(review N5)', (tester) async {
    await applySelfGuided(tester, taps: 0); // the sheet open, Self picked
    await tester.tap(find.text('Apply'));
    // No frame yet: the coaches are still being read. The member now picks
    // Coach Guided in the sheet behind the coming dialog.
    await tester.tap(find.text('Coach Guided').last, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.text('End coaching with Coach Avery Stone?'), findsOneWidget,
        reason: 'premise: asked to end coaching for Self Guided');
    await tester.tap(find.text('End & switch'));
    await tester.pumpAndSettle();
    expect(server.cancellations, hasLength(1), reason: 'premise: ended');
    expect(server.modeWrites.single, isNot(contains('coach_guided')),
        reason: 'THE defect: the coach was ended for Self Guided, then '
            'Coach Guided was written');
  });

  testWidgets('control: one tap, one write', (tester) async {
    server.hasCoach = false;
    await applySelfGuided(tester, taps: 1);
    expect(server.modeWrites, hasLength(1));
  });

  testWidgets('control: after "Keep my coach", Apply asks again',
      (tester) async {
    await applySelfGuided(tester, taps: 1);
    await tester.tap(find.text('Keep my coach'));
    await tester.pumpAndSettle();
    expect(server.cancellations, isEmpty, reason: 'premise: kept');
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(find.text('End coaching with Coach Avery Stone?'), findsOneWidget,
        reason: 'the guard is released after an apply that stopped');
  });
}
