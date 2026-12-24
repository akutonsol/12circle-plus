import 'dart:convert';

import 'package:circle_fitness/core/data/storage_object_missing.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 19 · NP-11 (rest) · Progress: three controls a screen reader read as
// plain text — Photos → the Start Photos slots (Front / Side / Back, in the
// three-across layout and in the large-text rows) and the "Add Photo" card,
// and the Log Weight sheet's "Add Note". Each did something on a tap and said
// nothing about it. They are now buttons. (The "couldn't open" slot variant
// was already a button: M17.)
//
// MOCKED: a fake PostgREST/Storage server answering empty (no baseline, no
// photos); the Log Weight sheet from a launcher (the M18 NP-7 pattern).
// HOW TO SEE IT FAIL: progress_screen.dart from
// cplus-run/mission19/before_copies/a11y/.

const _uid = '00000000-0000-4000-8000-0000000019a1';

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
    // M23 R2 · E-19: the baselines are signed in ONE request
    // (`createSignedUrlsResult`): a POST to `sign/progress-photos` naming the
    // paths, answered as the storage API answers it, one entry per path.
    if (request.url.path == '/storage/v1/object/sign/progress-photos') {
      final paths =
          ((jsonDecode((request as http.Request).body) as Map)['paths'] as List)
              .cast<String>();
      return _json([
        for (final p in paths)
          {
            'path': p,
            'signedURL': null,
            'error':
                storageObjectMissingError,
          },
      ], request);
    }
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

Widget _launcher(Widget Function() sheet) => MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (ctx) => TextButton(
            onPressed: () => showModalBottomSheet(
              context: ctx,
              isScrollControlled: true,
              builder: (_) => sheet(),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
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

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 20; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  /// Progress → Photos, at [textScale].
  Future<void> photos(WidgetTester t, {double textScale = 1}) async {
    await t.binding.setSurfaceSize(const Size(500, 2600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
            builder: (c, child) => MediaQuery(
                data: MediaQuery.of(c)
                    .copyWith(textScaler: TextScaler.linear(textScale)),
                child: child!),
            home: const ProgressScreen())));
    await settle(t);
    // At large text the tab row scrolls; Photos may be past its edge.
    await t.ensureVisible(find.text('Photos').first);
    await t.pump();
    await t.tap(find.text('Photos').first);
    await settle(t);
    expect(find.text('Start Photos'), findsOneWidget,
        reason: 'premise: on the Photos tab');
  }

  SemanticsData of(WidgetTester t, Finder f) =>
      t.getSemantics(f).getSemanticsData();

  testWidgets('the Start Photos slots and "Add Photo" are buttons', (t) async {
    final h = t.ensureSemantics();
    await photos(t);
    for (final side in ['Front', 'Side', 'Back']) {
      final slot = of(t, find.text(side).first);
      expect(slot.flagsCollection.isButton, isTrue,
          reason: 'THE defect: the empty $side slot read as plain text');
      expect(slot.label, contains(side));
      expect(slot.label, contains('Add'),
          reason: 'the slot still says what a tap does');
    }
    final add = of(t, find.text('Add Photo'));
    expect(add.flagsCollection.isButton, isTrue,
        reason: 'THE defect: "Add Photo" read as plain text');
    expect(add.label, contains('Capture current form'));
    await close(t);
    h.dispose();
  });

  testWidgets('large text: the Start Photos rows are buttons too', (t) async {
    final h = t.ensureSemantics();
    await photos(t, textScale: 2);
    for (final side in ['Front', 'Side', 'Back']) {
      final row = of(t, find.text(side).first);
      expect(row.flagsCollection.isButton, isTrue,
          reason: 'THE defect: the large-text $side row read as plain text');
      expect(row.label, contains(side));
    }
    await close(t);
    h.dispose();
  });

  testWidgets('control: "Add Photo" still opens the picker', (t) async {
    await photos(t);
    await t.tap(find.text('Add Photo'));
    await settle(t);
    expect(find.text('Choose from Gallery'), findsOneWidget);
    await close(t);
  });

  testWidgets('Log Weight: "Add Note" is a button, and still opens the note',
      (t) async {
    final h = t.ensureSemantics();
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    await t.pumpWidget(_launcher(() => LogWeightSheet(
          initialKg: 80,
          onSaved: () {},
          writeRow: (table, row) async {},
        )));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    expect(of(t, find.text('Add Note')).flagsCollection.isButton, isTrue,
        reason: 'THE defect: "Add Note" read as plain text');
    await t.ensureVisible(find.text('Add Note'));
    await t.tap(find.text('Add Note'));
    await t.pumpAndSettle();
    expect(find.text('Remove Note'), findsOneWidget);
    expect(of(t, find.text('Remove Note')).flagsCollection.isButton, isTrue);
    h.dispose();
  });
}
