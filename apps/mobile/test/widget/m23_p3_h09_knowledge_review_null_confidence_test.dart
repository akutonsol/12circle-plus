import 'dart:convert';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/intelligence_review_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 23 · P3 · H-09 · Knowledge Review's attribute sort threw on a null
// confidence.
//
// The attribute cards are sorted by `confidence` with `... as num` on both
// sides. attribute_review_state (091) derives confidence as `(a.v)::int`,
// which is NULL for a JSON-null confidence; `null as num` threw a TypeError
// in build and the profile never drew. A missing confidence now sorts first
// (lowest — "needs review"), and the card already shows it as 0%.
//
// MOCKED: a fake PostgREST answering the queue and attribute_review_state
// RPCs; an admin's confirmed profile.
// HOW TO SEE IT FAIL: put back `((a.value as Map)['confidence'] as num)` in
// the sort — the build throws a TypeError.

class _Server extends http.BaseClient {
  Map<String, Object?> attrs = const {};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.endsWith('/rpc/intelligence_review_queue')) {
      return _json([
        {
          'exercise_id': 'e1',
          'name': 'Goblet Squat',
          'status': 'draft',
          'confidence': 80,
          'low_conf_count': 1,
        },
      ], request);
    }
    if (path.endsWith('/rpc/attribute_review_state')) {
      return _json(attrs, request);
    }
    return _json([], request);
  }

  http.StreamedResponse _json(Object body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

final _admin = User(
  id: '00000000-0000-4000-8000-0000000a2309',
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  createdAt: '2026-11-01T00:00:00Z',
);

void main() {
  final server = _Server();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: const FlutterAuthClientOptions(
          localStorage: EmptyLocalStorage(), detectSessionInUri: false),
      debug: false,
    );
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWith((ref) => _admin),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _admin.id, 'role': 'admin'}),
      ],
      child: const MaterialApp(home: IntelligenceReviewScreen()),
    ));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  double topOf(WidgetTester t, String text) => t.getTopLeft(find.text(text)).dy;

  testWidgets(
      'an attribute with a null confidence draws (first, at 0%) instead of '
      'throwing', (t) async {
    server.attrs = {
      'primary_muscle': {'confidence': 60, 'review_status': 'pending'},
      'movement_pattern': {'confidence': null, 'review_status': 'pending'},
      'equipment': {'confidence': 95, 'review_status': 'auto'},
    };
    await open(t);
    expect(t.takeException(), isNull,
        reason: 'THE defect: `null as num` threw in the sort');
    expect(find.text('Goblet Squat'), findsOneWidget);
    expect(find.text('movement pattern'), findsOneWidget);
    expect(find.text('primary muscle'), findsOneWidget);
    expect(find.text('equipment'), findsOneWidget);
    expect(find.text('0%'), findsOneWidget,
        reason: 'the card already shows a missing confidence as 0%');
    expect(topOf(t, 'movement pattern'), lessThan(topOf(t, 'primary muscle')),
        reason: 'a missing confidence sorts first (needs review)');
    expect(topOf(t, 'primary muscle'), lessThan(topOf(t, 'equipment')));
    await close(t);
  });

  testWidgets('control: numeric confidences keep their low-first order',
      (t) async {
    server.attrs = {
      'equipment': {'confidence': 95, 'review_status': 'auto'},
      'primary_muscle': {'confidence': 60, 'review_status': 'pending'},
    };
    await open(t);
    expect(t.takeException(), isNull);
    expect(topOf(t, 'primary muscle'), lessThan(topOf(t, 'equipment')));
    await close(t);
  });
}
