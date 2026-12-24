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

// Mission 19 · RV-REST L-4 (M18 lib review) · an asynchronous parent.
//
// `onFound` answers `Object?`, and only a literal `false` meant "not taken".
// A parent that answers asynchronously (for example `Future<bool>`, awaiting
// a save) returns a Future, which is not `false`: the scanner took every
// answer as "taken" and kept its spinner for ever — M18's R6-F3 hang, which
// the type does not flag. The only caller today (`_logFromBarcode`) answers
// synchronously, so it was latent. The view now waits for a Future's answer
// and reads that.
//
// Harness as m18_barcode_ignored_resumes_test.dart (a camera that starts;
// OpenFoodFacts and PostgREST are fakes). HOW TO SEE IT FAIL:
// barcode_scan_view.dart from cplus-run/mission19/before_copies/rvrest/.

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
    setFailureSink((_) {});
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
      'an async parent answering "not taken": the spinner goes and '
      'it scans again', (t) async {
    final answer = Completer<bool>();
    await mount(t, (_) => answer.future);
    await detect(t);
    expect(off.calls, 1, reason: 'premise: looked up');
    answer.complete(false);
    await t.pump();
    await t.pump();
    expect(spinner, findsNothing,
        reason: 'THE defect: a Future is not `false`; the spinner stayed');
    expect(find.text('Point camera at a food barcode'), findsOneWidget);
    await t.pump(const Duration(seconds: 2));
    await detect(t);
    expect(off.calls, 2, reason: 'THE defect: it never scanned again');
    await close(t);
  });

  testWidgets(
      'an async "not taken" that comes after the view has gone is not an '
      'error', (t) async {
    final answer = Completer<bool>();
    await mount(t, (_) => answer.future);
    await detect(t);
    expect(off.calls, 1, reason: 'premise: looked up');
    await t.pumpWidget(const SizedBox()); // the member left the scanner
    answer.complete(false);
    await t.pump();
    await t.pump();
    expect(t.takeException(), isNull,
        reason: 'the view was gone: nothing is redrawn (setState after '
            'dispose)');
    await t.pump(const Duration(seconds: 3));
  });

  testWidgets('control: an async parent answering "taken" keeps the spinner',
      (t) async {
    await mount(t, (_) async => true);
    await detect(t);
    expect(spinner, findsOneWidget,
        reason: 'as before: the parent replaces the view');
    await t.pump(const Duration(seconds: 2));
    await detect(t);
    expect(off.calls, 1, reason: 'a taken product is not looked up again');
    await close(t);
  });

  testWidgets('control: a synchronous "not taken" still resumes', (t) async {
    await mount(t, (_) => false);
    await detect(t);
    expect(spinner, findsNothing);
    await close(t);
  });
}
