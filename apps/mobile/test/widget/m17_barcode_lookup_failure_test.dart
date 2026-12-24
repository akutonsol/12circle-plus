// Mission 17 · NUT-1 · a barcode that could not be looked up is not "not
// found".
//
// `NutritionService.lookupBarcode` checks the cached `foods` table, then
// OpenFoodFacts, and ended each in `catch (_) {}`: a lookup that failed
// (offline, a server error) returned null, exactly as a product that does not
// exist. The scanner then told the member "Barcode 123 not found. Try the AI
// scan or search." — about a product that may well be there — and nothing was
// recorded.
//
// Now null means every source answered and none has the product (an
// OpenFoodFacts 404 is its answer "not found"). A lookup that failed is
// recorded and thrown, and the scanner says it could not look the barcode up:
// "Check your connection and try again." when the network failed, "Try again
// in a moment." otherwise. A product found anywhere is still returned (a failed
// cache read is recorded, not said).
//
// Harness: barcode_missing_values_test's — the member-switch PostgREST (whose
// `foods` read can be offline or fail) and a fake OpenFoodFacts adapter on the
// real service; the real BarcodeScanView, its scanner's platform channels
// answered (camera denied) and a detection delivered through its onDetect.
// MOCKED.
// HOW TO SEE IT FAIL: the two files from
// cplus-run/mission17/before_copies/nut1/ (failfirst/m17_nut1_prefix.log).
import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/presentation/widgets/barcode_scan_view.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../support/member_switch_server.dart';

enum _Answer { found, notFound, offline, serverError }

/// OpenFoodFacts: the product, its 404 "product not found", no connection, or
/// a 500.
class _Off implements HttpClientAdapter {
  _Answer answer = _Answer.notFound;
  int calls = 0;

  /// While set and not completed, an answer waits for it (a slow network).
  Completer<void>? hold;
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    calls++;
    if (hold != null) await hold!.future;
    ResponseBody json(Object body, int status) =>
        ResponseBody.fromString(jsonEncode(body), status, headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        });
    switch (answer) {
      case _Answer.found:
        return json({
          'status': 1,
          'product': {
            'product_name': 'Granola',
            'nutriments': {
              'energy-kcal_100g': 450,
              'proteins_100g': 10,
              'carbohydrates_100g': 60,
              'fat_100g': 18,
            },
          },
        }, 200);
      case _Answer.notFound:
        return json({'status': 0, 'status_verbose': 'product not found'}, 404);
      case _Answer.serverError:
        return json({'error': 'SECRET'}, 500);
      case _Answer.offline:
        throw DioException.connectionError(
            requestOptions: options, reason: 'no connection SECRET');
    }
  }

  @override
  void close({bool force = false}) {}
}

const _granola = {
  'name': 'Granola',
  'calories': 450.0,
  'protein': 10.0,
  'carbs': 60.0,
  'fat': 18.0,
};
const _notFound = 'Barcode 123 not found. Try the AI scan or search.';
const _offlineSaid =
    "Couldn't look up barcode 123. Check your connection and try again.";
const _laterSaid = "Couldn't look up barcode 123. Try again in a moment.";

void main() {
  final server = MemberSwitchServer();
  final reported = <AppFailure>[];
  final off = _Off();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const scanner = 'dev.steenbakker.mobile_scanner/scanner';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('$scanner/method'),
        (call) async => switch (call.method) {
              'state' => 2, // denied: the view stays up
              'request' => false,
              _ => null,
            });
    for (final name in ['event', 'deviceOrientation']) {
      messenger.setMockMethodCallHandler(
          MethodChannel('$scanner/$name'), (call) async => null);
    }
    await initTwoMemberSupabase(server);
    NutritionService.openFoodFacts.httpClientAdapter = off;
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    off
      ..answer = _Answer.notFound
      ..calls = 0
      ..hold = null;
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Iterable<String> origins() => reported.map((f) => f.origin);
  const cacheRead = 'GET foods:$memberA';

  /// The lookup's outcome: what it returned, or that it threw.
  Future<(Map<String, dynamic>?, Object?)> lookup() async {
    try {
      return (await NutritionService().lookupBarcode('123'), null);
    } catch (e) {
      return (null, e);
    } finally {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  group('the lookup', () {
    test('OpenFoodFacts unreachable: thrown and recorded, not "not found"',
        () async {
      off.answer = _Answer.offline;
      final (found, error) = await lookup();
      expect(found, isNull);
      expect(error, isNotNull,
          reason: 'THE defect: a failed lookup returned null — "not found"');
      expect(origins(), ['NutritionService.lookupBarcode']);
    });

    test('OpenFoodFacts answers 500: thrown and recorded', () async {
      off.answer = _Answer.serverError;
      final (_, error) = await lookup();
      expect(error, isNotNull,
          reason: 'THE defect: a failed lookup returned null — "not found"');
      expect(origins(), ['NutritionService.lookupBarcode']);
    });

    test(
        'the cache could not be read and OpenFoodFacts has no such product: '
        'thrown (the cache was never checked)', () async {
      server.fails.add(cacheRead);
      final (_, error) = await lookup();
      expect(error, isNotNull,
          reason: 'THE defect: an unchecked cache read as "not found"');
      expect(origins(), contains('NutritionService.lookupBarcode'));
    });

    test('control: no source has it — null, nothing recorded', () async {
      final (found, error) = await lookup();
      expect((found, error), (null, null));
      expect(off.calls, 1, reason: 'premise: OpenFoodFacts was asked');
      expect(reported, isEmpty);
    });

    test('control: OpenFoodFacts has it — returned', () async {
      off.answer = _Answer.found;
      final (found, error) = await lookup();
      expect(found, _granola);
      expect(error, isNull);
      expect(reported, isEmpty);
    });

    test(
        'the cache read is offline but OpenFoodFacts has it: returned, as '
        'before — and the failed read is recorded', () async {
      server.offline.add(cacheRead);
      off.answer = _Answer.found;
      final (found, error) = await lookup();
      expect(found, _granola, reason: 'as before');
      expect(error, isNull);
      expect(origins(), ['NutritionService.lookupBarcode'],
          reason: 'THE defect: a failed read was swallowed, nothing recorded');
    });

    test('control: the cache has it — returned, OpenFoodFacts not asked',
        () async {
      server.rows['foods'] = {
        memberA: [
          {
            'name': 'Granola',
            'calories_per_100g': 450,
            'protein_per_100g': 10,
            'carbs_per_100g': 60,
            'fat_per_100g': 18,
          }
        ],
      };
      off.answer = _Answer.offline;
      final (found, error) = await lookup();
      expect(found, _granola);
      expect(error, isNull);
      expect(off.calls, 0);
      expect(reported, isEmpty);
    });
  });

  group('the scanner', () {
    final foundFoods = <Map<String, dynamic>>[];

    Future<void> scan(WidgetTester t) async {
      foundFoods.clear();
      await t.pumpWidget(MaterialApp(
          home: Scaffold(body: BarcodeScanView(onFound: foundFoods.add))));
      await t.pump();
      t.widget<MobileScanner>(find.byType(MobileScanner)).onDetect!(
          const BarcodeCapture(barcodes: [Barcode(rawValue: '123')]));
      for (var i = 0; i < 6; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump(const Duration(milliseconds: 50));
      }
    }

    Future<void> close(WidgetTester t) async {
      await t.pump(const Duration(seconds: 3));
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 1));
    }

    for (final (what, answer, said) in [
      ('offline', _Answer.offline, _offlineSaid),
      ('a server error', _Answer.serverError, _laterSaid),
    ]) {
      testWidgets('$what: says it could not look it up — not "not found"',
          (t) async {
        off.answer = answer;
        await scan(t);
        expect(find.text(_notFound), findsNothing,
            reason: 'THE defect: a failed lookup was said as "not found"');
        expect(find.text(said), findsOneWidget);
        expect(foundFoods, isEmpty);
        await close(t);
      });
    }

    // Final review R2-F6: the barcode is still in view after a failure, and
    // the camera reports it again many times a second. Each was looked up —
    // and, since NUT-1, reported — at once. After a failure the scanner waits
    // until its message has shown (2 s), as its comment always said.
    Future<void> detectAgain(WidgetTester t) async {
      t.widget<MobileScanner>(find.byType(MobileScanner)).onDetect!(
          const BarcodeCapture(barcodes: [Barcode(rawValue: '123')]));
      for (var i = 0; i < 6; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump(const Duration(milliseconds: 50));
      }
    }

    testWidgets(
        'offline: the same barcode is not looked up and reported again until '
        'the message has shown', (t) async {
      off.answer = _Answer.offline;
      await scan(t);
      expect(off.calls, 1, reason: 'premise: looked up once');
      final reports = reported.length;
      expect(reports, greaterThan(0), reason: 'premise: the failure reported');
      await detectAgain(t);
      expect(off.calls, 1,
          reason: 'THE defect: looked up again at once, and reported again');
      expect(reported, hasLength(reports));
      expect(find.text(_offlineSaid), findsOneWidget,
          reason: 'the message stays');
      await t.pump(const Duration(seconds: 2));
      await detectAgain(t);
      expect(off.calls, 2, reason: 'after the pause it scans again');
      await close(t);
    });

    // Post-review F2: the spinner says a lookup is running. After a failure
    // none is, and it turned over the failure message for 2 s.
    testWidgets('offline: no spinner over the failure message', (t) async {
      off.answer = _Answer.offline;
      await scan(t);
      expect(find.text(_offlineSaid), findsOneWidget, reason: 'premise');
      expect(find.byType(CircularProgressIndicator), findsNothing,
          reason: 'THE defect: a spinner over "Couldn\'t look up…"');
      await close(t);
    });

    // Post-review F1: each result that is not a product schedules its own 2 s
    // pause. A "not found" scans again at once, so a later lookup can still be
    // running when the earlier pause ends — which ended the later one's wait
    // too: a second lookup started beside it, and a failure that came next
    // was cleared early.
    testWidgets(
        'an earlier "not found" pause does not end a later lookup that is '
        'still running', (t) async {
      await scan(t);
      expect(find.text(_notFound), findsOneWidget, reason: 'premise');
      final slow = Completer<void>();
      off
        ..answer = _Answer.offline
        ..hold = slow;
      await detectAgain(t);
      expect(off.calls, 2, reason: 'premise: the second lookup started');
      expect(find.text('Looking up barcode…'), findsOneWidget,
          reason: 'premise: and is still running');
      await t.pump(const Duration(seconds: 2)); // the first pause ends
      expect(find.text('Looking up barcode…'), findsOneWidget,
          reason: 'THE defect: the first pause cleared the running lookup');
      await detectAgain(t);
      expect(off.calls, 2,
          reason: 'THE defect: a third lookup started beside the second');
      slow.complete();
      for (var i = 0; i < 6; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump(const Duration(milliseconds: 50));
      }
      expect(find.text(_offlineSaid), findsOneWidget,
          reason: 'premise: the second lookup failed');
      await t.pump(const Duration(milliseconds: 1500));
      expect(find.text(_offlineSaid), findsOneWidget,
          reason: 'its message shows for its own 2 s');
      await close(t);
    });

    testWidgets('control: after "not found" it scans again at once, as before',
        (t) async {
      await scan(t);
      expect(off.calls, 1, reason: 'premise');
      await detectAgain(t);
      expect(off.calls, 2);
      await close(t);
    });

    testWidgets('control: a product no source has is "not found", as before',
        (t) async {
      await scan(t);
      expect(find.text(_notFound), findsOneWidget);
      expect(foundFoods, isEmpty);
      await close(t);
    });

    testWidgets('control: a product found is handed on, as before', (t) async {
      off.answer = _Answer.found;
      await scan(t);
      expect(foundFoods, [_granola]);
      await close(t);
    });
  });
}
