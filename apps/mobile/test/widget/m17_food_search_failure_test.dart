// Mission 17 · NUT-2 · a food search that could not reach the food database
// says so.
//
// Add Meal's search shows the common foods that match at once, then merges in
// the cached `foods` table and OpenFoodFacts. Both searches ended in
// `catch (_) { return []; }`: offline, or with OpenFoodFacts failing, the
// spinner went away and the list simply held fewer foods — the member could
// not tell "the database has nothing like that" from "the database was not
// searched", and nothing was recorded.
//
// Now each failure is recorded and thrown. When the OpenFoodFacts search
// failed the sheet says, where the spinner was: "Couldn't search the food
// database. Check your connection and try again." (offline) or "… Try again in
// a moment." (anything else); whatever was found is still shown. A failed
// cache read alone is recorded, not said (OpenFoodFacts' results include what
// the cache holds). The line goes with the next search.
//
// Harness: barcode_missing_values_test's — the real Add Meal sheet over the
// member-switch PostgREST (whose `foods` read can fail) and a fake
// OpenFoodFacts adapter. MOCKED.
// HOW TO SEE IT FAIL: the files from cplus-run/mission17/before_copies/nut2/
// (failfirst/m17_nut2_prefix.log).
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

enum _Answer { products, none, offline, serverError }

/// OpenFoodFacts' search.
class _Off implements HttpClientAdapter {
  _Answer answer = _Answer.none;
  final asked = <String>[];
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    asked.add('${options.queryParameters['search_terms']}');
    ResponseBody json(Object body, int status) =>
        ResponseBody.fromString(jsonEncode(body), status, headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        });
    switch (answer) {
      case _Answer.products:
        return json({
          'products': [
            {
              'code': '0001',
              'product_name': 'Crunchy Oat Clusters',
              'brands': 'Acme',
              'nutriments': {
                'energy-kcal_100g': 450,
                'proteins_100g': 10,
                'carbohydrates_100g': 60,
                'fat_100g': 18,
              },
            },
          ],
        }, 200);
      case _Answer.none:
        return json({'products': []}, 200);
      case _Answer.serverError:
        return json({'error': 'SECRET'}, 503);
      case _Answer.offline:
        throw DioException.connectionError(
            requestOptions: options, reason: 'no connection SECRET');
    }
  }

  @override
  void close({bool force = false}) {}
}

const _offlineSaid =
    "Couldn't search the food database. Check your connection and try again.";
const _laterSaid = "Couldn't search the food database. Try again in a moment.";
const _found = 'Crunchy Oat Clusters';
const _cached = 'Crunchy Cached Granola';

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];
  final off = _Off();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
    NutritionService.openFoodFacts.httpClientAdapter = off;
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    off
      ..answer = _Answer.none
      ..asked.clear();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Iterable<String> origins() => reported.map((f) => f.origin);
  const cacheRead = 'GET foods:$memberA';

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 1600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () => showModalBottomSheet<void>(
                context: ctx,
                isScrollControlled: true,
                builder: (_) => AddMealSheet(onLogged: () {}),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await t.tap(find.text('open'));
    await settle(t);
  }

  Future<void> search(WidgetTester t, String q) async {
    await t.enterText(find.widgetWithText(TextField, 'Search foods'), q);
    await settle(t, 10);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  for (final (what, answer, said) in [
    ('offline', _Answer.offline, _offlineSaid),
    ('a server error', _Answer.serverError, _laterSaid),
  ]) {
    testWidgets(
        'OpenFoodFacts $what: the sheet says the database could not be '
        'searched, and records it', (t) async {
      off.answer = answer;
      await open(t);
      await search(t, 'crunchy');
      expect(off.asked, ['crunchy'], reason: 'premise: it was searched');
      expect(find.text('Searching food database…'), findsNothing);
      expect(find.text(said), findsOneWidget,
          reason: 'THE defect: a failed search looked like one that found '
              'nothing');
      expect(origins(), ['NutritionService.searchFoodsOnline']);
      await close(t);
    });
  }

  testWidgets(
      'OpenFoodFacts offline: what the cache found is still shown, with the '
      'line', (t) async {
    off.answer = _Answer.offline;
    server.rows['foods'] = {
      memberA: [
        {
          'barcode': '0002',
          'name': _cached,
          'brand': 'Acme',
          'calories_per_100g': 400,
          'protein_per_100g': 9,
          'carbs_per_100g': 55,
          'fat_per_100g': 15,
        }
      ],
    };
    await open(t);
    await search(t, 'crunchy');
    expect(find.text(_cached), findsOneWidget);
    expect(find.text(_offlineSaid), findsOneWidget,
        reason: 'THE defect: a failed search looked like one that found '
            'nothing more');
    await close(t);
  });

  testWidgets(
      'the cache cannot be read but OpenFoodFacts answers: its foods shown, '
      'nothing said — the failed read recorded', (t) async {
    server.fails.add(cacheRead);
    off.answer = _Answer.products;
    await open(t);
    await search(t, 'crunchy');
    expect(find.text(_found), findsOneWidget, reason: 'as before');
    expect(find.text(_offlineSaid), findsNothing);
    expect(find.text(_laterSaid), findsNothing);
    expect(origins(), ['NutritionService.searchFoodsCached'],
        reason: 'THE defect: a failed read was swallowed, nothing recorded');
    await close(t);
  });

  testWidgets('the line goes with the next search', (t) async {
    off.answer = _Answer.offline;
    await open(t);
    await search(t, 'crunchy');
    expect(find.text(_offlineSaid), findsOneWidget,
        reason: 'THE defect: a failed search was not said');
    off.answer = _Answer.products;
    await search(t, 'crunchy oat');
    expect(find.text(_offlineSaid), findsNothing);
    expect(find.text(_found), findsOneWidget);
    await close(t);
  });

  group('controls: as before', () {
    testWidgets('OpenFoodFacts answers: its foods are shown, nothing said',
        (t) async {
      off.answer = _Answer.products;
      await open(t);
      await search(t, 'crunchy');
      expect(find.text(_found), findsOneWidget);
      expect(find.text(_offlineSaid), findsNothing);
      expect(find.text(_laterSaid), findsNothing);
      expect(reported, isEmpty);
      await close(t);
    });

    testWidgets('OpenFoodFacts has nothing like it: nothing said', (t) async {
      await open(t);
      await search(t, 'crunchy');
      expect(off.asked, ['crunchy'], reason: 'premise');
      expect(find.text('Searching food database…'), findsNothing);
      expect(find.text(_offlineSaid), findsNothing);
      expect(find.text(_laterSaid), findsNothing);
      expect(reported, isEmpty);
      await close(t);
    });

    testWidgets('offline, a common food still matches at once', (t) async {
      off.answer = _Answer.offline;
      await open(t);
      await search(t, 'salmon');
      expect(find.text('Salmon'), findsOneWidget);
      await close(t);
    });
  });
}
