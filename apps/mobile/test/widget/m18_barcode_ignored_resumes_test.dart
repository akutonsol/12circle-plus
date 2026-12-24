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

// Mission 18 · R6-F3 of the Mission 17 post-reviews: a product found that the
// parent does NOT take left the scanner frozen.
//
// After a lookup finds a product, the view hands it to `onFound` and keeps
// scanning paused with its spinner on, until the parent replaces it. The
// parent ignores a product while a meal is still being saved, or once the
// account has changed (`_logFromBarcode`). Then nothing replaced the view: the
// spinner turned for ever and no barcode was looked up again until the member
// left the barcode mode.
//
// Now `onFound` may answer `false` (not taken): the view drops the spinner and
// scans again after the same 2 s pause a "not found" gets (so a barcode still
// in view is not looked up on every frame). No new words are shown.
//
// Harness as m17_barcode_lookup_failure_test.dart. MOCKED (OpenFoodFacts and
// PostgREST are fakes). HOW TO SEE IT FAIL: before_copies/scan/
// (failfirst/m18_scan_prefix.log).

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

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const scanner = 'dev.steenbakker.mobile_scanner/scanner';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('$scanner/method'),
        (call) async => switch (call.method) {
              // M19 · NP-6: a camera that starts. It was 'denied' (2), only
              // to keep the view up; a denied camera now says so in the
              // pill, where this test reads the usual prompt. On a device a
              // denied camera detects nothing.
              'state' => 1,
              'start' => {
                'textureId': 1,
                'numberOfCameras': 1,
                'size': {'width': 640.0, 'height': 480.0},
              },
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
    off.calls = 0;
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  final handed = <Map<String, dynamic>>[];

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

  Future<void> mount(WidgetTester t, {required bool take}) async {
    handed.clear();
    await t.pumpWidget(
        MaterialApp(home: Scaffold(body: BarcodeScanView(onFound: (food) {
      handed.add(food);
      return take;
    }))));
    await t.pump();
  }

  Future<void> close(WidgetTester t) async {
    await t.pump(const Duration(seconds: 3));
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  }

  final spinner = find.byType(CircularProgressIndicator);

  testWidgets('a product the parent does not take: no spinner left turning',
      (t) async {
    await mount(t, take: false);
    await detect(t);
    expect(handed, hasLength(1), reason: 'premise: found and handed on');
    expect(spinner, findsNothing,
        reason: 'THE defect: the lookup spinner stayed on for ever');
    expect(find.text('Point camera at a food barcode'), findsOneWidget,
        reason: 'the usual prompt, no new words');
    await close(t);
  });

  testWidgets(
      'a product the parent does not take: after the pause it scans again; '
      'not on every frame before', (t) async {
    await mount(t, take: false);
    await detect(t);
    expect(off.calls, 1, reason: 'premise');
    await detect(t);
    expect(off.calls, 1,
        reason: 'the barcode still in view is not looked up again at once');
    await t.pump(const Duration(seconds: 2));
    await detect(t);
    expect(off.calls, 2,
        reason: 'THE defect: the scanner stayed paused, nothing scanned again');
    expect(handed, hasLength(2));
    await close(t);
  });

  testWidgets('control: a product taken stays handed on, spinner as before',
      (t) async {
    await mount(t, take: true);
    await detect(t);
    expect(handed, hasLength(1));
    expect(spinner, findsOneWidget,
        reason: 'as before: the parent replaces the view; until then the '
            'scanner waits');
    await t.pump(const Duration(seconds: 2));
    await detect(t);
    expect(off.calls, 1, reason: 'a taken product is not looked up again');
    await close(t);
  });
}
