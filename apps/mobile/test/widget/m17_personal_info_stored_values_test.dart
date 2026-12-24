import 'dart:convert';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 17 · RM-4 · Personal Info put a stored measurement back in its field
// rounded, and saving the form wrote the rounded number.
//
// Since RM-1 a height or weight is read with up to two decimals ("172.5",
// "72,25"). But the form filled Height with `toStringAsFixed(0)` and the two
// weights with `toStringAsFixed(1)`: a stored 172.5 cm showed as "173" and
// 72.25 kg as "72.3", and the next Save — to change a name or a phone number —
// wrote 173 and 72.3 over what the member had entered. Now a stored value is
// shown at the precision the field accepts, up to two decimals ("172.5",
// "72.25"); a whole value looks as before ("180" cm, "78.0" kg). A value stored with more (a weight converted from
// pounds) is shown, and saved, to two decimals: the field could not hold more,
// and before it was shown to one.
//
// Harness: m17_personal_info_numbers_test.dart's (a fake PostgREST that
// answers the PATCH). MOCKED.
// HOW TO SEE IT FAIL: personal_info_screen.dart from
// cplus-run/mission17/before_copies/rm4/.

const _uid = '00000000-0000-4000-8000-0000000017a4';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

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

/// Answers the PATCH with the row, as a saved update does.
class _Server extends http.BaseClient {
  final List<Map<String, Object?>> patches = [];
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/user_profiles') &&
        request.method == 'PATCH') {
      patches.add(Map<String, Object?>.from(
          jsonDecode(await request.finalize().bytesToString()) as Map));
      return http.StreamedResponse(
          Stream.value(utf8.encode('[{"id":"$_uid"}]')), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return http.StreamedResponse(Stream.value(utf8.encode('[]')), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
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
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  setUp(() => server.patches.clear());

  Future<void> open(WidgetTester tester,
      {Object? height = 180,
      Object? weight = 82.5,
      Object? goal = 78.0}) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        currentUserProfileProvider.overrideWith((ref) async => {
              'id': _uid,
              'first_name': 'Jordan',
              'last_name': 'Lee',
              'role': 'client',
              'height_cm': height,
              'weight_kg': weight,
              'weight_goal_kg': goal,
              'gender': 'female',
              'training_days_per_week': 4,
            }),
      ],
      child: const MaterialApp(home: PersonalInfoScreen()),
    ));
    await tester.pumpAndSettle();
  }

  /// The text field in the row labelled [label].
  Finder fieldOf(String label) => find.descendant(
      of: find.ancestor(of: find.text(label), matching: find.byType(Row)),
      matching: find.byType(TextField));

  Future<void> save(WidgetTester tester) async {
    await tester.tap(find.text('Save').first);
    await tester.pumpAndSettle();
  }

  String shown(WidgetTester tester, String label) =>
      tester.widget<TextField>(fieldOf(label)).controller!.text;

  testWidgets(
      '172.5 cm, 72.25 kg and 68.75 kg are shown as stored, and a '
      'save of another field keeps them', (tester) async {
    await open(tester, height: 172.5, weight: 72.25, goal: 68.75);
    expect(shown(tester, 'Height (cm)'), '172.5',
        reason: 'THE defect: shown as "173"');
    expect(shown(tester, 'Current Weight (kg)'), '72.25',
        reason: 'THE defect: shown as "72.3"');
    expect(shown(tester, 'Goal Weight (kg)'), '68.75',
        reason: 'THE defect: shown as "68.8"');
    await tester.enterText(find.byType(TextField).first, 'Jordana');
    await save(tester);
    expect(server.patches, hasLength(1), reason: 'premise: saved');
    final p = server.patches.single;
    expect(p['first_name'], 'Jordana', reason: 'premise');
    expect([
      p['height_cm'],
      p['weight_kg'],
      p['weight_goal_kg']
    ], [
      172.5,
      72.25,
      68.75
    ], reason: 'THE defect: 173, 72.3 and 68.8 were saved');
  });

  testWidgets(
      'a weight stored with more decimals than the field takes is '
      'shown to two, and the form still saves', (tester) async {
    await open(tester, weight: 72.5747);
    expect(shown(tester, 'Current Weight (kg)'), '72.57',
        reason: 'THE defect: shown as "72.6"');
    await save(tester);
    expect(find.text('Enter a valid number for weight.'), findsNothing,
        reason: 'a stored value must never make the form unsavable');
    expect(server.patches.single['weight_kg'], 72.57,
        reason: 'THE defect: 72.6 was saved');
  });

  testWidgets('control: whole and one-decimal values look as before',
      (tester) async {
    await open(tester);
    expect(shown(tester, 'Height (cm)'), '180');
    expect(shown(tester, 'Current Weight (kg)'), '82.5');
    expect(shown(tester, 'Goal Weight (kg)'), '78.0');
    await save(tester);
    expect([
      server.patches.single['height_cm'],
      server.patches.single['weight_kg'],
      server.patches.single['weight_goal_kg']
    ], [
      180,
      82.5,
      78
    ]);
  });

  testWidgets('control: nothing stored, nothing shown', (tester) async {
    await open(tester, height: null, weight: null, goal: null);
    for (final label in [
      'Height (cm)',
      'Current Weight (kg)',
      'Goal Weight (kg)'
    ]) {
      expect(shown(tester, label), isEmpty);
    }
  });
}
