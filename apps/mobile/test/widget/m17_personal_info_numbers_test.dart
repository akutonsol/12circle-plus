import 'dart:convert';

import 'package:circle_fitness/core/utils/decimal_input.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 17 · RM-1 · Personal Info saved a different number from the one typed.
//
// Height, Current Weight and Goal Weight used `TextInputType.number` with a
// `[0-9.]` input formatter, and the save read them with `double.tryParse`:
//  * "72,5" (a European keyboard's decimal) lost its comma as it was typed:
//    the field read "725" and 725 kg was saved to user_profiles.weight_kg
//    (plain numeric, no CHECK), which the plan generator reads;
//  * "6a2" became 62;
//  * on iOS `TextInputType.number` has no decimal key, so "80.5" — the field's
//    own hint — could not be typed.
// `lib/core/utils/decimal_input.dart` exists for exactly these three failures,
// and every other measured-value screen uses it. MOCKED (fake PostgREST).
//
// HOW TO SEE IT FAIL: personal_info_screen.dart from
// cplus-run/mission17/before_copies/rm1/ (failfirst/m17_rm1_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000017a1';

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

  Future<void> open(WidgetTester tester) async {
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
              'height_cm': 180,
              'weight_kg': 82.5,
              'weight_goal_kg': 78.0,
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

  testWidgets('"72,5" kg is kept as typed and saved as 72.5, not 725',
      (tester) async {
    await open(tester);
    await tester.enterText(fieldOf('Current Weight (kg)'), '72,5');
    await tester.pump();
    expect(
        tester
            .widget<TextField>(fieldOf('Current Weight (kg)'))
            .controller!
            .text,
        '72,5',
        reason: 'THE defect: the formatter dropped the comma and left "725"');
    await save(tester);
    expect(server.patches, hasLength(1));
    expect(server.patches.single['weight_kg'], 72.5,
        reason: 'THE defect: 725 kg was saved');
  });

  testWidgets('"6a2" cm is refused and nothing is saved, never read as 62',
      (tester) async {
    await open(tester);
    await tester.enterText(fieldOf('Height (cm)'), '6a2');
    await save(tester);
    expect(server.patches, isEmpty,
        reason: 'THE defect: the formatter turned "6a2" into 62 and saved it');
    expect(find.text('Enter a valid number for height.'), findsOneWidget);
  });

  testWidgets('the three measurements offer a decimal key on every platform',
      (tester) async {
    await open(tester);
    for (final label in [
      'Height (cm)',
      'Current Weight (kg)',
      'Goal Weight (kg)'
    ]) {
      expect(tester.widget<TextField>(fieldOf(label)).keyboardType,
          decimalKeyboard,
          reason: 'THE defect: TextInputType.number has no decimal key on iOS');
    }
  });

  testWidgets('control: "80.5" saves 80.5; a cleared goal saves null',
      (tester) async {
    await open(tester);
    await tester.enterText(fieldOf('Current Weight (kg)'), '80.5');
    await tester.enterText(fieldOf('Goal Weight (kg)'), '');
    await save(tester);
    expect(server.patches.single['weight_kg'], 80.5);
    expect(server.patches.single['weight_goal_kg'], isNull);
    expect(server.patches.single['height_cm'], 180);
  });

  test(
      'the payload reads a comma decimal and refuses "1,200" rather than '
      'guessing', () {
    Map<String, dynamic> payloadFor(String weight) => buildPersonalInfoPayload(
          firstName: 'A',
          lastName: 'B',
          gender: null,
          dateOfBirth: null,
          phone: '',
          isCoach: false,
          height: '',
          weight: weight,
          goalWeight: '',
          fitnessGoal: null,
          activityLevel: null,
          trainingDays: 3,
          trainingLocation: null,
          nutritionGoal: null,
        );
    expect(payloadFor('72,5')['weight_kg'], 72.5,
        reason: 'THE defect: double.tryParse("72,5") is null: refused');
    expect(() => payloadFor('1,200'), throwsFormatException);
    expect(() => payloadFor('-72'), throwsFormatException);
    expect(payloadFor('80')['weight_kg'], 80);
  });
}
