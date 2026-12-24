// Mission 18 · CH-7: the Personal Info avatar picker had no button role or
// name.
//
// A bare GestureDetector round the photo and its camera badge: a screen
// reader announced an image (or nothing), not a control, and the caption
// "Tap to change photo" was separate plain text that could not be pressed.
// Now the control is a button named with that caption (the screen's own
// words; no new copy), and the caption is not read a second time.
//
// Harness: m17_personal_info_stored_values_test.dart's, copied (the real
// screen, the profile read overridden). The picker itself is not opened.
//
// HOW TO SEE IT FAIL: run against cb3b883's personal_info_screen.dart: the
// node labelled "Tap to change photo" is plain text, not a button, and has
// no tap action.
import 'dart:convert';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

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
            }),
      ],
      child: const MaterialApp(home: PersonalInfoScreen()),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('the photo is a button named "Tap to change photo"',
      (tester) async {
    final handle = tester.ensureSemantics();
    await open(tester);
    final named = find.bySemanticsLabel('Tap to change photo');
    expect(named, findsOneWidget,
        reason: 'one node: the caption is not read a second time');
    expect(
        tester.getSemantics(named),
        matchesSemantics(
            label: 'Tap to change photo', isButton: true, hasTapAction: true),
        reason: 'THE defect: plain text beside an unnamed tap target');
    handle.dispose();
  });

  // M18 · FT-7: the screen reader's own tap opens the picker (a pointer tap
  // goes to the GestureDetector, not to the Semantics action). The gallery
  // channel is counted and answers "cancelled".
  testWidgets('the screen reader\'s tap opens the photo picker',
      (tester) async {
    var pickerCalls = 0;
    const channel = MethodChannel('plugins.flutter.io/image_picker');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      pickerCalls++;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final handle = tester.ensureSemantics();
    await open(tester);
    final node =
        tester.getSemantics(find.bySemanticsLabel('Tap to change photo'));
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await tester.pumpAndSettle();
    expect(pickerCalls, 1);
    handle.dispose();
  });
}
