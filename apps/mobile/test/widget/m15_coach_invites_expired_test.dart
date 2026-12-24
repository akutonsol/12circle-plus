import 'dart:convert';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';


import 'package:circle_fitness/core/notifications/notification_watcher.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart' as held;

// Mission 15, coach–client D4: SENT INVITES on the coach's Requests tab.
//
// The server never writes 'expired': an invite past its expires_at stays
// status 'pending', and accept_coach_invite (migration 218) refuses it. The
// list drew the stored status, so an invite that could no longer be accepted
// read "Pending" for ever. And when an invite WAS accepted, the server's
// 'invite_accepted' notification re-read nothing, so it stayed "Pending" until
// the app restarted.
//
// Harness: coach_invite_reports_outcome_test.dart's.

const _uid = '00000000-0000-4000-8000-0000000c1a5e';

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


class _Server extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(Stream.value(utf8.encode('[]')), 200,
          request: request, headers: {'content-type': 'application/json'});
}

String _iso(DateTime t) => t.toUtc().toIso8601String();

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

  group('the status an invite is shown with', () {
    final now = DateTime.utc(2026, 12, 6, 12);
    Map<String, dynamic> inv(String status, String? expires) =>
        {'status': status, 'expires_at': expires};

    test('pending and past its expiry: expired (the server refuses it)', () {
      expect(inviteStatusShown(inv('pending', _iso(now.subtract(const Duration(minutes: 1)))), now),
          'expired');
      expect(inviteStatusShown(inv('pending', _iso(now)), now), 'expired',
          reason: 'accept_coach_invite refuses expires_at <= now()');
    });
    test('pending and not yet expired: pending', () {
      expect(inviteStatusShown(inv('pending', _iso(now.add(const Duration(days: 2)))), now),
          'pending');
    });
    test('no expiry (NULL never expires): pending', () {
      expect(inviteStatusShown(inv('pending', null), now), 'pending');
    });
    test('an unreadable expiry is not guessed: the stored status', () {
      expect(inviteStatusShown(inv('pending', 'not a time'), now), 'pending');
    });
    test('accepted stays accepted, whatever its expiry', () {
      expect(inviteStatusShown(inv('accepted', _iso(now.subtract(const Duration(days: 9)))), now),
          'accepted');
    });
  });

  group('invite_accepted re-reads the coach\'s sent invites', () {
    test('the list is read again', () async {
      var reads = 0;
      final container = ProviderContainer(overrides: [
        sentInvitesProvider.overrideWith((ref) async {
          reads++;
          return const <Map<String, dynamic>>[];
        }),
      ]);
      addTearDown(container.dispose);
      container.listen(sentInvitesProvider, (_, __) {});
      await container.read(sentInvitesProvider.future);
      expect(reads, 1);

      refreshForNotification('invite_accepted', container.invalidate);
      await container.read(sentInvitesProvider.future);
      expect(reads, 2,
          reason: 'THE defect: an accepted invite read "Pending" until restart');
    });
  });

  testWidgets('SENT INVITES: a lapsed invite reads Expired, a live one Pending',
      (tester) async {
    tester.view.physicalSize = const Size(1000, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final now = DateTime.now().toUtc();
    await tester.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(Supabase.instance.client.auth.currentUser),
        coachClientsProvider.overrideWith((ref) async => const []),
        clientCheckinsProvider.overrideWith((ref) async => const []),
        clientWorkoutLogsProvider.overrideWith((ref) async => const []),
        coachNotificationsProvider.overrideWith((ref) => Stream.value(const [])),
        currentUserProfileProvider.overrideWith((ref) async => null),
        currentUserDisplayNameProvider.overrideWithValue('Coach'),
        pendingRequestsProvider.overrideWith((ref) async => const []),
        coachSubmittedCheckinsProvider.overrideWith((ref) async => const []),
        coachLeaderboardProvider.overrideWith((ref) async => const []),
        coachTriageSignalsProvider.overrideWith((ref) async => const []),
        coachAiSignalsProvider.overrideWith((ref) async => const []),
        // Marked as this coach's own rows, as the real read marks them.
        sentInvitesProvider.overrideWith((ref) => held.ownedRead(_uid, () async => [
              {'invitee_email': 'old@example.com', 'status': 'pending',
               'created_at': _iso(now.subtract(const Duration(days: 9))),
               'expires_at': _iso(now.subtract(const Duration(days: 2)))},
              {'invitee_email': 'new@example.com', 'status': 'pending',
               'created_at': _iso(now),
               'expires_at': _iso(now.add(const Duration(days: 7)))},
            ])),
      ],
      child: const MaterialApp(home: CoachDashboardScreen()),
    ));
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    await tester.tap(find.text('Requests').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    Finder badgeOn(String email) => find.descendant(
        of: find.ancestor(of: find.text(email), matching: find.byType(Row)).first,
        matching: find.byWidgetPredicate((w) =>
            w is Text && (w.data == 'Pending' || w.data == 'Expired')));
    expect(tester.widget<Text>(badgeOn('old@example.com')).data, 'Expired',
        reason: 'THE defect: an invite that can no longer be accepted read Pending');
    expect(tester.widget<Text>(badgeOn('new@example.com')).data, 'Pending');
  });
}
