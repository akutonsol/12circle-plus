import 'dart:convert';

import 'package:circle_fitness/features/checkins/data/models/checkin_model.dart';
import 'package:circle_fitness/features/checkins/presentation/checkin_hub_sections.dart';
import 'package:circle_fitness/features/checkins/presentation/daily_checkin_screen.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart'
    show todayScoreProvider, weekScoresProvider;
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';

// Mission 17 · UX-13 · the Weekly Check-In at large text.
//
// Found by a fit-matrix sweep of the check-in screens (the hub fits all 16
// cases; this screen overflowed in 10 of them):
//  * the Submit button ("Submit Check-In", or "Send to <coach>") was a fixed
//    56 dp single-line Row: from 1.3× at 320–360 dp and from 2× everywhere it
//    overflowed, by up to 472 px, and its label was cut;
//  * the header's "Week streak" pill sat unbounded beside the title: from 2×
//    it pushed the row past the screen.
// The button's label now wraps, centred, and the button grows past 56 dp
// when it must; the pill takes what the title leaves and its words wrap. The
// title keeps its one-line ellipsis (P5-APP-03). Nothing is shrunk.
//
// Harness: as m17_progress_tab_links_test.dart (a signed-in client over a fake
// PostgREST with no rows; overridden providers). MOCKED.
// HOW TO SEE IT FAIL: daily_checkin_screen.dart from
// cplus-run/mission17/before_copies/ux13/ (failfirst/m17_ux13_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000017d3';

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

/// A signed-in client with no rows anywhere.
class _Server extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final single =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    if (request.url.path.endsWith('/user_profiles')) {
      final row = {'id': _uid, 'role': 'client', 'onboarding_complete': true};
      return _json(single ? row : [row], request);
    }
    return _json(single ? null : [], request);
  }

  http.StreamedResponse _json(Object? body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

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

  Future<void> open(WidgetTester t, {String? coach}) async {
    final container = ProviderContainer(overrides: [
      assignedCoachProvider.overrideWith((ref) async => null),
      ownedAssignedCoachStateProvider.overrideWithValue(
          AsyncData(coach == null ? null : {'first_name': coach})),
      checkinHistoryProvider
          .overrideWith((ref) async => const <WeeklyCheckin>[]),
      todayScoreProvider.overrideWith((ref) async => const <String, dynamic>{}),
      weekScoresProvider
          .overrideWith((ref) async => const <Map<String, dynamic>>[]),
      myScoreProvider.overrideWith((ref) async => null),
      recentScoreEventsProvider
          .overrideWith((ref) async => const <Map<String, dynamic>>[]),
    ]);
    addTearDown(container.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: DailyCheckinScreen()))));
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  Finder screen() => find.byType(DailyCheckinScreen);

  /// Brings [text] wholly on screen and checks it is there, whole.
  Future<void> expectReachable(WidgetTester t, Finder text, double w) async {
    await t.scrollUntilVisible(text, 200,
        scrollable: find
            .descendant(of: screen(), matching: find.byType(Scrollable))
            .first);
    await Scrollable.ensureVisible(t.element(text), alignment: 0.5);
    await t.pump();
    final r = t.getRect(text);
    expect(r.left, greaterThanOrEqualTo(-0.5));
    expect(r.right, lessThanOrEqualTo(w + 0.5),
        reason: 'THE defect: cut off at the right');
  }

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets('$w dp at ${s}x: the check-in fits, nothing shrunk',
          (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h, s);
        await open(t);
        expect(find.text('Weekly Check-In'), findsWidgets,
            reason: 'premise: the form is shown');
        await expectReachable(t, find.text('Submit Check-In'), w.toDouble());
        expect(overflowsIn(t, seen, screen()), isEmpty,
            reason: 'THE defect: the Submit button or the streak pill '
                'overflowed');
        expectTextNotShrunk(t, screen(), s);
        await close(t);
      });
    }
  }

  testWidgets('a long coach name: "Send to …" fits at 320 dp, 1.3x', (t) async {
    final seen = recordOverflows();
    fitWindow(t, 320, 568, 1.3);
    await open(t, coach: 'Alexandria-Josephine');
    final send = find.text('Send to Alexandria-Josephine');
    await expectReachable(t, send, 320);
    expect(overflowsIn(t, seen, screen()), isEmpty, reason: 'THE defect');
    await close(t);
  });

  testWidgets('control: at 1x on 390 dp the button is 56 dp, one line',
      (t) async {
    fitWindow(t, 390, 844, 1.0);
    await open(t);
    final label = find.text('Submit Check-In');
    await expectReachable(t, label, 390);
    expectWholeOnOneLine(t, label);
    final button = find
        .ancestor(of: label, matching: find.byType(AnimatedContainer))
        .first;
    expect(t.getSize(button).height, 56);
    await close(t);
  });
}
