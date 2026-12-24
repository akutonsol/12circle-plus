import 'dart:convert';
import 'dart:typed_data';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import '../support/member_switch_server.dart';

// Mission 25 · W1 · EA-I4-16 (REVIEW_I4_ERRORS_A11Y §2 I4-16) · the food cache
// write's failure is recorded.
//
// NutritionService._cacheFoods writes an OpenFoodFacts hit into the `foods`
// table, fire-and-forget, so the next lookup of that barcode is instant and
// works offline. It ended `catch (_) {}`: a write that failed every time (RLS,
// a schema change) was invisible, and offline lookups silently never warmed —
// an unrecorded swallow (rule O). It is now recorded as
// 'NutritionService._cacheFoods'. Nothing else changes: still fire-and-forget,
// never thrown, and the lookup still answers with what it found.
//
// MOCKED: a fake PostgREST (MemberSwitchServer, whose `foods` upsert answers
// 500 when asked to) and a fake OpenFoodFacts (Dio adapter).
// HOW TO SEE IT FAIL: nutrition_service.dart from mission25/impl/W1/before/.

/// OpenFoodFacts, answering [answer] to everything.
class _Off implements HttpClientAdapter {
  Object answer = const {};
  @override
  Future<ResponseBody> fetch(RequestOptions options,
          Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async =>
      ResponseBody.fromString(jsonEncode(answer), 200, headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      });
  @override
  void close({bool force = false}) {}
}

const _nutriments = {
  'energy-kcal_100g': 250,
  'proteins_100g': 5,
  'carbohydrates_100g': 40,
  'fat_100g': 9.5,
};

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
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// The fire-and-forget write has been sent and answered.
  Future<void> cacheWriteAnswered() async {
    for (var i = 0; i < 20; i++) {
      if (server.answered
          .any((r) => r.method == 'POST' && r.target == 'foods')) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(
        server.answered.where((r) => r.method == 'POST' && r.target == 'foods'),
        hasLength(1),
        reason: 'premise: the cache write was sent once');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  List<AppFailure> cacheRecords() => [
        for (final f in reported)
          if (f.origin == 'NutritionService._cacheFoods') f,
      ];

  group('barcode lookup', () {
    setUp(() => off.answer = {
          'status': 1,
          'product': {
            'product_name': 'Granola',
            'brands': 'Acme',
            'nutriments': _nutriments,
          },
        });

    test('THE defect: a failed cache write was not recorded', () async {
      server.fails.add('POST foods:$memberA');
      final hit = await NutritionService().lookupBarcode('5000000000001');
      expect(hit?['name'], 'Granola',
          reason: 'the lookup still answers with what it found');
      expect(hit?['calories'], 250);
      await cacheWriteAnswered();
      expect(cacheRecords(), hasLength(1),
          reason: 'THE defect: `catch (_) {}` dropped it without a trace');
      expect(cacheRecords().single.error, isA<PostgrestException>());
      expect(reported, hasLength(1), reason: 'nothing else is recorded');
    });

    test('control: a cache write that succeeds records nothing', () async {
      final hit = await NutritionService().lookupBarcode('5000000000001');
      expect(hit?['name'], 'Granola');
      await cacheWriteAnswered();
      expect(reported, isEmpty);
    });
  });

  group('online search', () {
    setUp(() => off.answer = {
          'products': [
            {
              'code': '5000000000002',
              'product_name': 'Muesli',
              'brands': 'Acme',
              'nutriments': _nutriments,
            },
          ],
        });

    test('THE defect: a failed cache write was not recorded', () async {
      server.fails.add('POST foods:$memberA');
      final found = await NutritionService().searchFoodsOnline('muesli');
      expect([for (final f in found) f.name], ['Muesli'],
          reason: 'the search still answers with what it found');
      await cacheWriteAnswered();
      expect(cacheRecords(), hasLength(1),
          reason: 'THE defect: `catch (_) {}` dropped it without a trace');
      expect(reported, hasLength(1));
    });
  });
}
