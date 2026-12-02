import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/classes/data/live_class_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// DD-F3 (deep-dive 2026-12-02). getMyCreatedClasses caught every failure and
// returned [], so a coach whose class list could not be read was told "No
// classes yet / Tap New Class", and coach_classes_screen's error branch
// ("Could not load classes.") was unreachable.

const _uid = '00000000-0000-4000-8000-0000000001f3';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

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
  Future<void> setItem({required String key, required String value}) async => _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

class _Server extends http.BaseClient {
  int status = 200;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = status == 200 ? '[]' : '{"message":"boom","code":"XX000"}';
    return http.StreamedResponse(Stream.value(utf8.encode(body)), status,
        request: request, headers: {'content-type': 'application/json'});
  }
}

void main() {
  late _Server server;
  final reported = <AppFailure>[];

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
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  test('a failed read is an error (reported once), not an empty list', () async {
    server.status = 500;
    await expectLater(LiveClassService().getMyCreatedClasses(), throwsA(anything),
        reason: 'THE defect: the failure came back as [] -- "No classes yet"');
    expect(reported.map((f) => f.origin), ['LiveClassService.getMyCreatedClasses']);
  });

  test('control: a real empty answer is still []', () async {
    server.status = 200;
    expect(await LiveClassService().getMyCreatedClasses(), isEmpty);
    expect(reported, isEmpty);
  });
}
