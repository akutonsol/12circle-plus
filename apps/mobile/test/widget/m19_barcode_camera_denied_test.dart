import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/presentation/widgets/barcode_scan_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

// Mission 19 · NP-6 · Barcode scan with camera access denied.
//
// `MobileScanner` had no `errorBuilder`, so a member who had declined camera
// access saw mobile_scanner's default error box — in a release build "An
// unexpected error occurred." — under the pill still saying "Point camera at
// a food barcode": no cause, no way forward, and nothing reported. The AI
// scan on the same sheet already says "allow camera access in Settings"
// (ai_scan_view.dart, P0-FL-56a). Now:
//  * access denied → the pill says the AI scan's words; a member's choice is
//    not a fault, so nothing is reported;
//  * any other camera failure → the house "Couldn't open your camera — …"
//    sentence, reported once (nutrition.barcode.camera);
//  * a camera that starts → the usual prompt (control).
// A lookup's own message still takes the pill while it shows.
//
// MOCKED: mobile_scanner's platform channels (the m18 scanner pattern), with
// the camera's permission state and its start answer chosen per test; the
// failure sink.
// HOW TO SEE IT FAIL: barcode_scan_view.dart from
// cplus-run/mission19/before_copies/np6/.

const _scanner = 'dev.steenbakker.mobile_scanner/scanner';
const _denied =
    "Couldn't open your camera — allow camera access in Settings, then try "
    'again.';
const _prompt = 'Point camera at a food barcode';

/// The camera: its permission state (0 undetermined, 1 granted, 2 denied) and
/// what `start` does.
int _state = 2;
Object? Function() _start = () => null;

void main() {
  final reported = <AppFailure>[];

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('$_scanner/method'),
        (call) async => switch (call.method) {
              'state' => _state,
              'request' => false,
              'start' => _start(),
              _ => null,
            });
    for (final name in ['event', 'deviceOrientation']) {
      messenger.setMockMethodCallHandler(
          MethodChannel('$_scanner/$name'), (call) async => null);
    }
  });

  setUp(() {
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> mount(WidgetTester t) async {
    await t.pumpWidget(MaterialApp(
        home: Scaffold(body: BarcodeScanView(onFound: (_) => null))));
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('access denied: says to allow camera access in Settings',
      (t) async {
    _state = 2;
    _start = () => null;
    await mount(t);
    expect(find.text(_denied), findsOneWidget,
        reason: 'THE defect: the cause and the way forward were not said');
    expect(find.text(_prompt), findsNothing,
        reason: 'THE defect: the pill still asked to point the camera');
    // Not mobile_scanner's own box (its icon, and in a debug build the
    // code's message; in a release build "An unexpected error occurred.").
    expect(find.byIcon(Icons.error), findsNothing,
        reason: "THE defect: the package's error box was shown");
    expect(find.text(MobileScannerErrorCode.permissionDenied.message),
        findsNothing);
    expect(
        find.text(MobileScannerErrorCode.genericError.message), findsNothing);
    expect(reported, isEmpty,
        reason: "a member's choice is not a fault to report");
  });

  testWidgets('another camera failure: says so, and is reported once',
      (t) async {
    _state = 1;
    _start = () => throw PlatformException(code: 'CAMERA_BROKEN');
    await mount(t);
    expect(find.textContaining("Couldn't open your camera — "), findsOneWidget,
        reason: 'THE defect: a generic box said nothing of the camera');
    expect(find.textContaining('Settings'), findsNothing,
        reason: 'not a permission problem');
    expect(find.text(_prompt), findsNothing);
    expect(reported.map((f) => f.origin), ['nutrition.barcode.camera'],
        reason: 'THE defect: the failure reached no one');
    expect(find.byIcon(Icons.error), findsNothing);
    // Rebuilds do not report it again.
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
    expect(reported, hasLength(1));
  });

  testWidgets('control: a camera that starts shows the usual prompt',
      (t) async {
    _state = 1;
    _start = () => {
          'textureId': 1,
          'numberOfCameras': 1,
          'currentTorchState': 0,
          'size': {'width': 640.0, 'height': 480.0},
        };
    await mount(t);
    expect(find.text(_prompt), findsOneWidget);
    expect(find.textContaining("Couldn't open your camera"), findsNothing);
    expect(reported, isEmpty);
  });
}
