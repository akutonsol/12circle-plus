import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/intelligence_review_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 19 · core sweep AJ-3 · Knowledge Review: a failed "Finalize
// profile" did nothing visible, and a failed attribute read spun for ever.
//
// `finalizeIntelligence` answers null for any failure; the screen stopped
// being busy and said nothing — the editor could not tell "refused" from
// "not pressed", and nothing was recorded. `attributeReviewState` answers
// null for any failure; the profile's attributes stayed a spinner with no
// end and no retry. Now a failed Finalize says "Couldn't finalize this
// profile" (the house helper), is recorded once and does not advance; a
// failed attribute read is the house "Couldn't load this profile's
// attributes" card with Try again, recorded once.
//
// MOCKED: a fake PostgREST answering the queue, attribute_review_state and
// finalize_intelligence RPCs by flag; an admin's confirmed profile; the
// failure sink.
// HOW TO SEE IT FAIL: intelligence_review_screen.dart from
// cplus-run/mission19/before_copies/aj3/.

class _Server extends http.BaseClient {
  bool attrsFail = false, finalizeFail = false;
  int attrReads = 0, finalizes = 0;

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
        {
          'exercise_id': 'e2',
          'name': 'Push Up',
          'status': 'draft',
          'confidence': 85,
          'low_conf_count': 1,
        },
      ], 200, request);
    }
    if (path.endsWith('/rpc/attribute_review_state')) {
      attrReads++;
      return attrsFail
          ? _json({'code': 'XX000', 'message': 'internal error'}, 500, request)
          : _json({
              'primary_muscle': {'confidence': 60, 'review_status': 'pending'},
            }, 200, request);
    }
    if (path.endsWith('/rpc/finalize_intelligence')) {
      finalizes++;
      return finalizeFail
          ? _json({'code': 'XX000', 'message': 'internal error'}, 500, request)
          : _json('approved', 200, request);
    }
    return _json([], 200, request);
  }

  http.StreamedResponse _json(Object body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

final _admin = User(
  id: '00000000-0000-4000-8000-0000000019ab',
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  createdAt: '2026-11-01T00:00:00Z',
);

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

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

  setUp(() {
    server
      ..attrsFail = false
      ..finalizeFail = false
      ..attrReads = 0
      ..finalizes = 0;
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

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
    expect(find.text('Goblet Squat'), findsOneWidget,
        reason: 'premise: the first profile is shown');
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  testWidgets(
      'a failed Finalize says so, is recorded once, and does not '
      'advance', (t) async {
    await open(t);
    server.finalizeFail = true;
    await t.tap(find.text('Finalize profile'));
    await settle(t);
    expect(server.finalizes, 1);
    expect(
        find.textContaining("Couldn't finalize this profile"), findsOneWidget,
        reason: 'THE defect: a failed Finalize said nothing');
    expect(reported.where((f) => f.error is PostgrestException), hasLength(1),
        reason: 'THE defect: the failure was recorded nowhere');
    expect(find.text('Goblet Squat'), findsOneWidget,
        reason: 'the item does not advance');
    expect(find.text('1 of 2'), findsOneWidget);
    await close(t);
  });

  testWidgets('control: a Finalize that succeeds advances, says nothing wrong',
      (t) async {
    await open(t);
    await t.tap(find.text('Finalize profile'));
    await settle(t);
    expect(find.text('Push Up'), findsOneWidget);
    expect(find.textContaining("Couldn't"), findsNothing);
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets(
      "a failed attribute read is the house card, not a spinner; Try "
      'again reads again', (t) async {
    server.attrsFail = true;
    await open(t);
    expect(server.attrReads, 1);
    expect(find.byType(SectionLoadFailure), findsOneWidget,
        reason: 'THE defect: a spinner with no end and no retry');
    expect(find.textContaining("Couldn't load this profile's attributes"),
        findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(reported.where((f) => f.error is PostgrestException), hasLength(1));
    server.attrsFail = false;
    await t.tap(find.text('Try again'));
    await settle(t);
    expect(server.attrReads, 2);
    expect(find.byType(SectionLoadFailure), findsNothing);
    expect(find.text('primary muscle'), findsOneWidget);
    await close(t);
  });
}
