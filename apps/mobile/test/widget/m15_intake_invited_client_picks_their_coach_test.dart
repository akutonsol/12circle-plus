import 'dart:convert';

import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 15, coach–client D1: a client who arrived through a coach's invite
// could not pick that coach during intake.
//
// accept_coach_invite (migration 218) creates the relationship as
// initiated_by 'coach'. Intake's Choose Coach step then upserted the same
// (coach_id, client_id) row with initiated_by 'client', and the relationship
// trigger (migrations 113 / 192) refuses any change of initiated_by with 42501
// ("it decides who may activate"). The client was told "Couldn't select this
// coach" for the coach they had just accepted.
//
// The fix: a client already ACTIVE with the coach is linked, and nothing is
// written (and the coach is not told "New Client Added" a second time).
// Every other case is written exactly as before (initiated_by 'client'), so
// the server keeps deciding it: a coach-initiated relationship that was ended
// is still refused (independent security review F2). A CLIENT-initiated one
// the coach declined or ended is reopened, as before this change; whether that
// should stand is the owner's G-1 question (OD-M15-02), not decided here. The
// fake server below enforces policy 113 and the 192 trigger.

const _uid = '00000000-0000-4000-8000-0000000c0a22';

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

/// Answers like PostgREST, with the two server rules this test is about:
/// the insert policy (a client's own row must be initiated_by 'client' -- the
/// column default when the field is absent) and the immutability trigger (an
/// existing row's initiated_by never changes).
class _Server extends http.BaseClient {
  /// initiated_by of the row that already exists for (coach-a, this client),
  /// or null when there is none.
  String? existingInitiatedBy;

  /// That row's status.
  String existingStatus = 'active';

  /// The read of that row fails (500).
  bool existingReadFails = false;
  final linkBodies = <Map<String, dynamic>>[];
  final notices = <Map<String, dynamic>>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.contains('/auth/v1/')) {
      return _json({'error': 'offline'}, 400, request);
    }
    if (request.method == 'GET' && path.contains('user_profiles')) {
      return _json([
        {'id': _uid, 'onboarding_step': 23, 'onboarding_complete': false},
      ], 200, request);
    }
    if (request.method == 'POST' && path.endsWith('/coach_client_relationships')) {
      final raw = jsonDecode((request as http.Request).body);
      final body = Map<String, dynamic>.from(
          (raw is List ? raw.first : raw) as Map);
      linkBodies.add(body);
      final existing = existingInitiatedBy;
      if (existing != null) {
        // ON CONFLICT DO UPDATE sets every column sent.
        if (body.containsKey('initiated_by') && body['initiated_by'] != existing) {
          return _json({
            'code': '42501',
            'message': 'coach_client_relationships: initiated_by is immutable '
                '(it decides who may activate)',
          }, 403, request);
        }
        return _json([], 201, request);
      }
      // A new row: the insert policy, with the column default applied.
      final initiatedBy = body['initiated_by'] ?? 'client';
      if (initiatedBy != 'client' || body['client_id'] != _uid) {
        return _json({
          'code': '42501',
          'message': 'new row violates row-level security policy',
        }, 403, request);
      }
      return _json([], 201, request);
    }
    if (request.method == 'GET' && path.endsWith('/coach_client_relationships')) {
      final q = request.url.queryParameters;
      if (q['coach_id'] == 'eq.coach-a') {
        if (existingReadFails) {
          return _json({'message': 'read failed', 'code': 'XX000'}, 500, request);
        }
        return _json([
          if (existingInitiatedBy != null)
            {'status': existingStatus, 'initiated_by': existingInitiatedBy},
        ], 200, request);
      }
      return _json([], 200, request);
    }
    if (path.endsWith('/notifications')) {
      final raw = jsonDecode((request as http.Request).body);
      notices.add(Map<String, dynamic>.from((raw is List ? raw.first : raw) as Map));
      return _json([], 201, request);
    }
    return _json([], 200, request);
  }

  http.StreamedResponse _json(Object body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

const _coach = {
  'id': 'coach-a',
  'first_name': 'Avery',
  'last_name': 'Stone',
  'coach_title': 'Strength Coach',
  'is_full': false,
};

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
      ..existingInitiatedBy = null
      ..existingStatus = 'active'
      ..existingReadFails = false
      ..linkBodies.clear()
      ..notices.clear();
  });

  Future<void> pickCoach(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(430, 1400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      overrides: [
        availableCoachesProvider.overrideWith((ref) async => const [_coach]),
      ],
      child: const MaterialApp(home: IntakeFlowScreen()),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Select Coach'), findsOneWidget,
        reason: 'guard the premise: the flow opened on Choose Coach');

    await t.tap(find.text('Select Coach'));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('an invited client can pick the coach who invited them', (t) async {
    // The row accept_coach_invite made: active, initiated by the coach.
    server.existingInitiatedBy = 'coach';
    await pickCoach(t);

    expect(find.textContaining("Couldn't select this coach"), findsNothing,
        reason: 'THE defect: the upsert rewrote initiated_by and was refused');
    expect(find.text('Meet Coach Avery Stone'), findsOneWidget);
    expect(server.linkBodies, isEmpty,
        reason: 'already active with this coach: nothing to write');
    expect(server.notices.where((n) => n['type'] == 'new_client'), isEmpty,
        reason: 'the coach was already told by accept_coach_invite; nothing '
            'new happened (batch-2 review)');
  });

  testWidgets('a COACH-initiated relationship that was ended is not reopened '
      'from intake (the server still refuses, as before)', (t) async {
    server
      ..existingInitiatedBy = 'coach'
      ..existingStatus = 'cancelled';
    await pickCoach(t);

    expect(server.linkBodies.single['initiated_by'], 'client',
        reason: 'written exactly as before; the server decides');
    expect(find.text('Meet Coach Avery Stone'), findsNothing);
    expect(find.textContaining("Couldn't select this coach"), findsOneWidget);
  });

  testWidgets('control: a client with no relationship yet is linked as before',
      (t) async {
    await pickCoach(t);
    expect(server.notices.single['type'], 'new_client',
        reason: 'a new link: the coach is told, as before');

    expect(server.linkBodies.single, allOf(
        containsPair('initiated_by', 'client'),
        containsPair('status', 'active'),
        containsPair('client_id', _uid),
        containsPair('coach_id', 'coach-a')));
    expect(find.text('Meet Coach Avery Stone'), findsOneWidget);
    expect(find.textContaining("Couldn't select this coach"), findsNothing);
  });

  testWidgets('control: a client-initiated row is re-picked as before',
      (t) async {
    server
      ..existingInitiatedBy = 'client'
      ..existingStatus = 'pending';
    await pickCoach(t);

    expect(server.linkBodies.single['initiated_by'], 'client');
    expect(find.text('Meet Coach Avery Stone'), findsOneWidget);
  });

  testWidgets('a failed read of the existing row is not "none": the write is '
      'made as before and the server answers it', (t) async {
    server.existingReadFails = true;
    await pickCoach(t);

    expect(server.linkBodies, hasLength(1));
    expect(find.text('Meet Coach Avery Stone'), findsOneWidget);
  });
}
