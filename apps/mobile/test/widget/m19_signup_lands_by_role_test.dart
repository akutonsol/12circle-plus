import 'dart:convert';

import 'package:circle_fitness/features/auth/presentation/signup_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// M19 sweep A2 (test gap) · a sign-up that returns a session lands by the role
// chosen: coach → /coach-dashboard, Wellness Partner (vendor) → /vendor-portal,
// client → /intake (`signup_screen.dart`). Only the no-session branch was
// tested (signup_awaiting_confirmation_test.dart). Each case also checks the
// role sent to the server as sign-up metadata.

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

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

const _uid = '00000000-0000-4000-8000-00000000510b';

/// GoTrue's answer when the project does not ask for email confirmation: the
/// user AND a session.
class _AuthServer extends http.BaseClient {
  final sentRoles = <Object?>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    Object body = <String, Object?>{};
    if (request.url.path.endsWith('/signup')) {
      final sent = jsonDecode((request as http.Request).body) as Map;
      final meta = (sent['data'] as Map?) ?? const {};
      sentRoles.add(meta['role']);
      final exp = DateTime.now()
              .add(const Duration(days: 3650))
              .millisecondsSinceEpoch ~/
          1000;
      body = {
        'access_token': '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
            '${_b64({
              'sub': _uid,
              'role': 'authenticated',
              'exp': exp,
              'aud': 'authenticated'
            })}.not-verified-client-side',
        'token_type': 'bearer',
        'expires_in': 315360000,
        'refresh_token': 'test-refresh',
        'user': {
          'id': _uid,
          'aud': 'authenticated',
          'role': 'authenticated',
          'email': 'new@member.test',
          'app_metadata': {'provider': 'email'},
          'user_metadata': meta,
          'created_at': '2026-12-07T12:00:00Z',
        },
      };
    }
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(body))), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

final _server = _AuthServer();

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _server,
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  Future<void> signUpAs(WidgetTester t, String? chip) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2400);
    addTearDown(t.view.reset);
    Widget page(String name) => Scaffold(body: Text(name));
    final router = GoRouter(initialLocation: '/signup', routes: [
      GoRoute(path: '/signup', builder: (_, __) => const SignupScreen()),
      GoRoute(path: '/login', builder: (_, __) => page('SIGN IN')),
      GoRoute(path: '/intake', builder: (_, __) => page('INTAKE')),
      GoRoute(
          path: '/coach-dashboard',
          builder: (_, __) => page('COACH DASHBOARD')),
      GoRoute(
          path: '/vendor-portal', builder: (_, __) => page('VENDOR PORTAL')),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(
        ProviderScope(child: MaterialApp.router(routerConfig: router)));
    await t.pumpAndSettle();
    if (chip != null) {
      await t.tap(find.text(chip));
      await t.pump();
    }
    final fields = find.byType(TextField);
    await t.enterText(fields.at(0), 'New');
    await t.enterText(fields.at(1), 'Member');
    await t.enterText(fields.at(2), 'new@member.test');
    await t.enterText(fields.at(3), 'longenough1');
    await t.tap(find.text('I agree to the '));
    await t.pump();
    await t.ensureVisible(find.text('Create Account'));
    await t.tap(find.text('Create Account'));
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(Supabase.instance.client.auth.currentSession, isNotNull,
        reason: 'the premise: this sign-up returned a session');
  }

  tearDown(() async {
    await Supabase.instance.client.auth.signOut();
    _server.sentRoles.clear();
  });

  const pages = ['SIGN IN', 'INTAKE', 'COACH DASHBOARD', 'VENDOR PORTAL'];
  void expectOnly(String page) {
    for (final p in pages) {
      expect(find.text(p), p == page ? findsOneWidget : findsNothing,
          reason: p == page ? 'lands on $page' : 'not $p');
    }
  }

  testWidgets('a client (the default chip) lands on intake', (t) async {
    await signUpAs(t, null);
    expect(_server.sentRoles, ['client']);
    expectOnly('INTAKE');
  });

  testWidgets('a coach lands on the coach dashboard', (t) async {
    await signUpAs(t, 'Coach');
    expect(_server.sentRoles, ['coach']);
    expectOnly('COACH DASHBOARD');
  });

  testWidgets('a Wellness Partner lands on the vendor portal', (t) async {
    await signUpAs(t, 'Wellness Partner');
    expect(_server.sentRoles, ['vendor']);
    expectOnly('VENDOR PORTAL');
  });
}
