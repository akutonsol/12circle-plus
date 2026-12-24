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

// Mission 19 · review finding R-3 · an async `onFound` that throws left the
// barcode scanner stuck.
//
// L-4 made the view await a parent's Future answer. If that Future failed
// (a save that throws), the error escaped `_onDetect` uncaught — it is
// called from the scanner's barcode stream — and `_processing` /
// `_lookingUp` stayed true: the spinner and "Looking up barcode…" stayed,
// and every later barcode was dropped. The hang L-4 removed, reached through
// an error. A parent's failure is now recorded once and read as "not
// taken": the prompt is back, and it scans again after the usual pause.
//
// Harness as m19_barcode_async_parent_test (a camera that starts;
// OpenFoodFacts and PostgREST are fakes). HOW TO SEE IT FAIL:
// barcode_scan_view.dart from cplus-run/mission19/before_copies/r3/.

class _Found implements HttpClientAdapter {
  int calls = 0;
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    calls++;
    return ResponseBody.fromString(
        jsonEncode({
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
        }),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  final server = MemberSwitchServer();
  final off = _Found();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const scanner = 'dev.steenbakker.mobile_scanner/scanner';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('$scanner/method'),
        (call) async => switch (call.method) {
              'state' => 1,
              'start' => {
                  'textureId': 1,
                  'numberOfCameras': 1,
                  'size': {'width': 640.0, 'height': 480.0},
                },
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
    off.calls = 0;
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  final spinner = find.byType(CircularProgressIndicator);

  Future<void> detect(WidgetTester t) async {
    t
        .widget<MobileScanner>(find.byType(MobileScanner))
        .onDetect!(const BarcodeCapture(barcodes: [Barcode(rawValue: '123')]));
    for (var i = 0; i < 6; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> mount(WidgetTester t, BarcodeFoundCallback onFound) async {
    await t.pumpWidget(
        MaterialApp(home: Scaffold(body: BarcodeScanView(onFound: onFound))));
    await t.pump();
  }

  Future<void> close(WidgetTester t) async {
    await t.pump(const Duration(seconds: 3));
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  }

  testWidgets(
      'a parent whose answer fails: recorded, the spinner goes, and it '
      'scans again', (t) async {
    await mount(t, (_) async => throw StateError('the meal was not saved'));
    await detect(t);
    expect(off.calls, 1, reason: 'premise: looked up');
    expect(t.takeException(), isNull,
        reason: 'THE defect: the error escaped the barcode stream');
    expect(spinner, findsNothing, reason: 'THE defect: the spinner stayed');
    expect(find.text('Point camera at a food barcode'), findsOneWidget);
    expect(reported.map((f) => f.origin), ['nutrition.barcode.onFound']);
    await t.pump(const Duration(seconds: 2));
    await detect(t);
    expect(off.calls, 2, reason: 'THE defect: it never scanned again');
    await close(t);
  });

  testWidgets('a synchronous throw likewise (it escaped too)', (t) async {
    await mount(t, (_) => throw StateError('refused'));
    await detect(t);
    expect(t.takeException(), isNull);
    expect(spinner, findsNothing);
    expect(reported.map((f) => f.origin), ['nutrition.barcode.onFound']);
    await close(t);
  });
}
