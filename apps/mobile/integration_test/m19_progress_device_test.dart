// Mission 19 device run · D6 (Progress) and D7 (Progress at the largest
// system font) on the emulator.
//
//   D6  NP-11: Progress → Photos: the Start Photos slots (Front / Side /
//       Back) and "Add Photo" are buttons; the Log Weight sheet's "Add Note"
//       is a button. The driver saves the Android accessibility tree
//       (`uiautomator dump`), which is what TalkBack reads.
//   D7  the same at the system font size 2.0 (the large-text slot rows): no
//       overflow; screenshots.
//
// No backend: a signed-in fake session and a fake PostgREST/Storage on an
// unroutable address answering empty (no baseline, no photos), as
// test/widget/m19_progress_controls_announce_test.dart. Driven by
// cplus-run/mission19/device/drive.sh.

import 'dart:convert';

import 'package:circle_fitness/core/theme/twelve_circle_theme.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'm19_device_support.dart';

const _uid = '00000000-0000-4000-8000-0000000d0606';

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

class _Server extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.startsWith('/storage/v1/object/')) {
      return _json(
          {'statusCode': '404', 'error': 'not_found', 'message': 'no'}, request,
          status: 400);
    }
    final single =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    return _json(single ? {'weight_kg': 70.0} : [], request);
  }

  http.StreamedResponse _json(Object? body, http.BaseRequest r,
          {int status = 200}) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _Server(),
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  Future<void> run(WidgetTester t, String p) async {
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
            theme: TwelveCircleTheme.theme, home: const ProgressScreen())));
    await realFonts(t);
    await waitFor(t, () => find.text('Photos').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 30));
    await t.pump(const Duration(seconds: 1));
    await t.ensureVisible(find.text('Photos').first);
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.text('Photos').first);
    await waitFor(t, () => shown('Start Photos'),
        timeout: const Duration(seconds: 30));
    await t.pump(const Duration(seconds: 1));
    for (final side in ['Front', 'Side', 'Back']) {
      semantics(t, '$p slot $side', find.text(side).first);
    }
    await ready(t, '${p}_progress_photos_top');
    if (find.text('Add Photo').evaluate().isNotEmpty) {
      await t.ensureVisible(find.text('Add Photo'));
      await t.pump(const Duration(milliseconds: 400));
      semantics(t, '$p Add Photo', find.text('Add Photo'));
      await ready(t, '${p}_progress_add_photo');
    } else {
      mark('SEM $p Add Photo MISSING');
    }

    await t.pumpWidget(MaterialApp(
      theme: TwelveCircleTheme.theme,
      home: Scaffold(
        body: Builder(
          builder: (ctx) => Center(
            child: TextButton(
              onPressed: () => showModalBottomSheet<void>(
                context: ctx,
                isScrollControlled: true,
                builder: (_) => LogWeightSheet(
                  initialKg: 80,
                  onSaved: () {},
                  writeRow: (table, row) async {},
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.text('open'));
    await waitFor(t, () => shown('Add Note'),
        timeout: const Duration(seconds: 20));
    await t.pump(const Duration(milliseconds: 800));
    await t.ensureVisible(find.text('Add Note'));
    await t.pump(const Duration(milliseconds: 400));
    semantics(t, '$p Add Note', find.text('Add Note'));
    await ready(t, '${p}_log_weight_sheet');
  }

  testWidgets('D6: Progress controls on the device', (t) async {
    final overflows = watchOverflows('d6_progress');
    final h = t.ensureSemantics();
    await run(t, 'd6');
    mark('STATE d6_progress overflows=${overflows.length}');
    h.dispose();
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 2));
  });

  testWidgets('D7: Progress at the largest system font', (t) async {
    final overflows = watchOverflows('d7_progress');
    final h = t.ensureSemantics();
    try {
      await systemFontScale(t, 2.0);
      await run(t, 'd7');
      mark('STATE d7_progress overflows=${overflows.length}');
    } finally {
      await systemFontScale(t, 1.0);
      h.dispose();
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 2));
    }
  });
}
