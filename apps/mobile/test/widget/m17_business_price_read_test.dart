import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/presentation/coach_business_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 17 · MNY-3 · Business Profile's monthly price is read as every other
// price is (MNY-1).
//
// The price a coach sets on Business Profile is user_profiles.pricing_monthly:
// the price the marketplace shows on the coach's card. It was read with
// `double.tryParse`, unlike every other price field since MNY-1:
//  * "1e3" was saved as $1,000, and "149.999" with three decimals;
//  * "149,99" (a comma keyboard) was refused, where every other price field
//    reads it as 149.99;
//  * any number of digits was saved ("1234567890");
//  * the plain number keyboard has no decimal key on iOS, so $149.99 could not
//    be typed there at all.
// It is now read by parsePriceInput (a point or a comma, two decimals, at most
// nine whole digits), with the decimal keyboard. What is refused is said with
// the field's existing words, and nothing is sent — as "abc" and "-5" were
// already (business_profile_reports_what_happened_test). A stored price with
// more than two decimals (saved before this) is put back to the cent, so the
// form can still be saved (RM-4's rule).
//
// Harness: business_profile_reports_what_happened_test's — the real screen, a
// signed-in coach, a fake PostgREST that keeps each PATCH body. MOCKED.
// HOW TO SEE IT FAIL: coach_business_screen.dart from
// cplus-run/mission17/before_copies/mny3/ (failfirst/m17_mny3_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000b5f4d';
const _priceError = 'Enter a monthly price in dollars, e.g. 150.';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _sessionJson() {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  final jwt = '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': _uid,
        'role': 'authenticated',
        'exp': exp,
        'aud': 'authenticated'
      })}.'
      'not-verified-client-side';
  return jsonEncode({
    'access_token': jwt,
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
}

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => _sessionJson();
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
  Object? storedPrice = 149;
  final patches = <Map<String, Object?>>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.startsWith('/auth/v1/')) return _json({}, 200, request);
    if (path == '/rest/v1/user_profiles' && request.method == 'PATCH') {
      final body = await request.finalize().bytesToString();
      patches.add(Map<String, Object?>.from(jsonDecode(body) as Map));
      return _json([
        {'id': _uid}
      ], 200, request);
    }
    if (path == '/rest/v1/user_profiles' && request.method == 'GET') {
      final single =
          request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
      final profile = {
        'id': _uid,
        'bio': 'Real bio',
        'tagline': 'Real tagline',
        'pricing_monthly': storedPrice,
        'years_experience': 5,
        'specialties': ['HIIT'],
        'certifications': ['NASM-CPT'],
        'transformation_photo_urls': <String>[],
        'rating_avg': 0,
      };
      return single
          ? _json(profile, 200, request)
          : _json([profile], 200, request);
    }
    return _json([], 200, request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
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

  setUp(() async {
    server
      ..storedPrice = 149
      ..patches.clear();
    setFailureSink((_) {});
    if (Supabase.instance.client.auth.currentUser == null) {
      await Supabase.instance.client.auth.recoverSession(_sessionJson());
    }
  });

  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    t.view.physicalSize = const Size(1000, 2400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(const MaterialApp(home: CoachBusinessScreen()));
    await settle(t);
  }

  Finder priceField() => find.byType(TextField).at(2);
  TextField price(WidgetTester t) => t.widget<TextField>(priceField());

  Future<void> save(WidgetTester t) async {
    await t.tap(find.text('Save'));
    await settle(t);
  }

  for (final (typed, saved) in [('149,99', 149.99), ('49,5', 49.5)]) {
    testWidgets('"$typed" is saved as $saved', (t) async {
      await open(t);
      await t.enterText(priceField(), typed);
      await save(t);
      expect(server.patches, hasLength(1),
          reason: 'THE defect: a comma decimal was refused');
      expect(server.patches.single['pricing_monthly'], saved);
      expect(find.text('Profile updated!'), findsOneWidget);
    });
  }

  for (final bad in ['1e3', '149.999', '1234567890']) {
    testWidgets('"$bad" is refused and said; nothing is sent', (t) async {
      await open(t);
      await t.enterText(priceField(), bad);
      await save(t);
      expect(server.patches, isEmpty,
          reason: 'THE defect: "$bad" was saved as a price');
      expect(price(t).decoration?.errorText, _priceError);
      expect(price(t).controller!.text, bad, reason: 'what was typed is kept');
    });
  }

  testWidgets('the price field has a decimal key', (t) async {
    await open(t);
    expect(price(t).keyboardType,
        const TextInputType.numberWithOptions(decimal: true),
        reason: 'THE defect: no decimal key on iOS, so 149.99 could not be '
            'typed');
  });

  testWidgets(
      'a stored price with three decimals is put back to the cent, and the '
      'form still saves', (t) async {
    server.storedPrice = 149.999;
    await open(t);
    expect(price(t).controller!.text, '150',
        reason: 'shown to the cent the field reads (RM-4\'s rule), so the '
            'reader added here does not refuse it on the next Save');
    await save(t);
    expect(server.patches, hasLength(1));
    expect(server.patches.single['pricing_monthly'], 150);
  });

  group('controls: as before', () {
    for (final (typed, saved) in [
      ('149.99', 149.99),
      ('150', 150),
      ('0', 0),
      (' 99 ', 99),
    ]) {
      testWidgets('"$typed" is saved as $saved', (t) async {
        await open(t);
        await t.enterText(priceField(), typed);
        await save(t);
        expect(server.patches.single['pricing_monthly'], saved);
        expect(find.text('Profile updated!'), findsOneWidget);
      });
    }

    for (final bad in ['abc', '-5', '1,200']) {
      testWidgets('"$bad" is refused with the field\'s words', (t) async {
        await open(t);
        await t.enterText(priceField(), bad);
        await save(t);
        expect(server.patches, isEmpty);
        expect(price(t).decoration?.errorText, _priceError);
      });
    }

    testWidgets('a stored 149.5 is shown as "149.5"; a stored 149 as "149"',
        (t) async {
      server.storedPrice = 149.5;
      await open(t);
      expect(price(t).controller!.text, '149.5');
      await t.pumpWidget(const SizedBox());
      server.storedPrice = 149;
      await open(t);
      expect(price(t).controller!.text, '149');
    });
  });
}
