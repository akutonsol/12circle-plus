import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/presentation/widgets/barcode_scan_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 19 · review finding R-4 · after "allow camera access in Settings,
// then try again", the barcode view never tried again.
//
// NP-6 tells a member who declined camera access to allow it in Settings and
// try again. On Android, granting access in Settings does not restart the
// app, and mobile_scanner 6.0.11 does nothing on a resume here: it watches the
// app's lifecycle only when it made its own controller
// (`initMobileScanner`: `if (widget.controller == null) addObserver`), and
// this view passes one. The camera stayed black with the denied message
// until the scanner was closed and reopened. The view now starts the camera
// again when the app comes back from the background with access denied, so
// "try again" is coming back.
//
// Review F-1/F-2 (review_final): on Android, `start` while access is denied
// shows the permission dialog, and the dialog itself takes the app to
// inactive and back to resumed (never hidden). Retrying on every resume
// asked again the moment the member tapped Deny. The retry now needs a trip
// to the background (hidden) first; the dialog case below pins it.
//
// MOCKED: as m19_barcode_camera_denied_test (mobile_scanner's platform
// channels; the permission state and `start`'s answer per step), plus the
// app lifecycle through the test binding.
// HOW TO SEE IT FAIL: barcode_scan_view.dart from
// cplus-run/mission19/before_copies/r4/.

const _scanner = 'dev.steenbakker.mobile_scanner/scanner';
const _denied =
    "Couldn't open your camera — allow camera access in Settings, then try "
    'again.';
const _prompt = 'Point camera at a food barcode';

/// The camera: its permission state (0 undetermined, 1 granted, 2 denied) and
/// what `start` does.
int _state = 2;
Object? Function() _start = () => null;
int _starts = 0;

/// Permission requests: on a device each one is the system dialog.
int _requests = 0;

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
              'request' => (() {
                  _requests++;
                  return false;
                })(),
              'start' => (() {
                  _starts++;
                  return _start();
                })(),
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

  Future<void> resume(WidgetTester t) async {
    for (final s in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  /// The permission dialog closing: inactive and back, never hidden.
  Future<void> dialogCloses(WidgetTester t) async {
    for (final s in [AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  Object? started() => {
        'textureId': 1,
        'numberOfCameras': 1,
        'currentTorchState': 0,
        'size': {'width': 640.0, 'height': 480.0},
      };

  testWidgets(
      'access granted in Settings, then back to the app: the camera '
      'starts', (t) async {
    _state = 2;
    _start = () => null;
    _starts = 0;
    await mount(t);
    expect(find.text(_denied), findsOneWidget, reason: 'premise');
    _state = 1;
    _start = started;
    final before = _starts;
    await resume(t);
    expect(_starts, greaterThan(before),
        reason: 'THE defect: nothing tried again on return');
    expect(find.text(_prompt), findsOneWidget);
    expect(find.text(_denied), findsNothing);
    expect(reported, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('still denied on return: the same words, nothing reported',
      (t) async {
    _state = 2;
    _start = () => null;
    await mount(t);
    final asked = _requests;
    await resume(t);
    expect(_requests, asked + 1, reason: 'one try on return from Settings');
    expect(find.text(_denied), findsOneWidget);
    // Review F-1: Deny in the dialog that try showed does not ask again.
    await dialogCloses(t);
    expect(_requests, asked + 1);
    expect(reported, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
      'Deny in the permission dialog (inactive and back, never hidden): '
      'access is not asked for again', (t) async {
    _state = 2;
    _start = () => null;
    _starts = 0;
    await mount(t);
    expect(find.text(_denied), findsOneWidget, reason: 'premise');
    final before = _starts;
    final asked = _requests;
    await dialogCloses(t);
    await dialogCloses(t);
    expect(_requests, asked,
        reason: 'THE review defect: each Deny brought the dialog back');
    expect(_starts, before);
    expect(find.text(_denied), findsOneWidget);
    expect(reported, isEmpty);
    // … and a later trip to Settings still tries again.
    _state = 1;
    _start = started;
    await resume(t);
    expect(_starts, greaterThan(before));
    expect(find.text(_prompt), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('control: a running camera is not started again by this view',
      (t) async {
    _state = 1;
    _start = started;
    _starts = 0;
    await mount(t);
    expect(find.text(_prompt), findsOneWidget);
    final before = _starts;
    await resume(t);
    // Nothing starts it on resume: mobile_scanner does not watch the
    // lifecycle with a controller passed in (see the header), and this view
    // retries only when access was denied.
    expect(_starts, before);
    expect(reported, isEmpty);
    await t.pumpWidget(const SizedBox());
  });
}
