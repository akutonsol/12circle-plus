import 'dart:convert';

import 'package:circle_fitness/core/router/app_shell.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/notifications/domain/notification_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';

// Mission 17 · UX-3 · the bottom nav did not fit a 320 dp phone.
//
// Every item was a fixed 60 wide: the client's five are 5 × 60 + 32 = 332,
// the coach's four and the 72 FAB 4 × 60 + 72 + 32 = 344 — both wider than a
// 320 dp screen, at any text size. Now an item is 60 where there is room
// (nothing moves on 360 dp and up: the control) and shares the width where
// there is not.
//
// Text sizes 1.0 and 1.3 only: how the labels should behave above 1.3× is an
// owner decision (OD-M17-01, OWNER_DECISIONS_M17.md), not this item.
//
// Harness as app_shell_role_read_failure_test.dart. MOCKED.
// HOW TO SEE IT FAIL: app_shell.dart from cplus-run/mission17/before_copies/ux3/
// (failfirst/m17_ux3_prefix.log).

const _clientTabs = ['Home', 'Workouts', 'Nutrition', 'Check-In', 'Connect'];
const _coachTabs = ['Clients', 'Compliance', 'Programs', 'Check-ins'];

class _EmptyClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(Stream.value(utf8.encode('[]')), 200,
          request: request, headers: {'content-type': 'application/json'});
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

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _EmptyClient(),
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  /// The shell for a [role], on a page whose own top bar is not drawn.
  Future<void> pumpShell(WidgetTester t, String role) async {
    final user = User(
        id: 'user-a',
        appMetadata: const {},
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: '2026-11-01T00:00:00Z');
    final location = role == 'coach' ? '/coach-dashboard' : '/home';
    final router = GoRouter(initialLocation: location, routes: [
      GoRoute(
          path: location,
          builder: (_, state) => AppShell(
              currentLocation: state.uri.path, child: const SizedBox.expand())),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(user),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': 'user-a', 'role': role}),
        unreadCountProvider.overrideWith((ref) async => 0),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    // The coach FAB animates forever: pump, never settle.
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> unmount(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  }

  for (final (role, tabs) in [('client', _clientTabs), ('coach', _coachTabs)]) {
    for (final w in fitPhones.keys) {
      for (final s in [1.0, 1.3]) {
        testWidgets('$role nav fits $w dp at text $s×', (t) async {
          fitWindow(t, w, fitPhones[w]!, s);
          final seen = recordOverflows();
          await pumpShell(t, role);
          for (final tab in tabs) {
            expect(find.text(tab), findsOneWidget, reason: 'premise');
          }
          expect(overflowsIn(t, seen, find.byType(AppShell)), isEmpty,
              reason: 'THE defect: the $role nav overflowed at $w dp');
          // Every item is on the screen.
          for (final tab in tabs) {
            final r = t.getRect(find.text(tab));
            expect(r.left, greaterThanOrEqualTo(0));
            expect(r.right, lessThanOrEqualTo(w));
          }
          await unmount(t);
        });
      }
    }
  }

  testWidgets(
      'control: at 390 dp each item is still 60 wide, spaced as '
      'before', (t) async {
    fitWindow(t, 390, 844, 1.0);
    await pumpShell(t, 'client');
    final items = [
      for (final tab in _clientTabs)
        t.getRect(find
            .ancestor(of: find.text(tab), matching: find.byType(SizedBox))
            .first),
    ];
    for (final r in items) {
      expect(r.width, closeTo(60, 0.001));
    }
    // spaceAround over 390 - 32: centres at 16 + (2k + 1) × 35.8.
    for (var k = 0; k < 5; k++) {
      expect(items[k].center.dx, closeTo(16 + (2 * k + 1) * 35.8, 0.01));
    }
    await unmount(t);
  });
}
