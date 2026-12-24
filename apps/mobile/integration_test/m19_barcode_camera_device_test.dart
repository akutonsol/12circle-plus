// Mission 19 device run · D1, D9 (R-4 / RF1) and D11: the barcode scanner
// with the REAL camera plugin and the REAL Android permission dialog.
//
//   D1  camera access denied → the pill says to allow it in Settings; a
//       denial is not reported as a fault.
//   D9  after "Don't allow" no second dialog appears (RF1); after granting
//       in Settings and coming back, the camera starts by itself (R-4).
//   D11 with the camera running, the app goes Home for 30 s and returns:
//       recorded (pre-existing behaviour; mobile_scanner does no lifecycle
//       handling with a controller passed in).
//
// Driven with cplus-run/mission19/device/drive.sh, which taps the system
// dialog, opens Settings and presses Home when this test says `DO …`.
// No backend: `onFound` answers nothing and no food lookup is made.

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/theme/twelve_circle_theme.dart';
import 'package:circle_fitness/features/nutrition/presentation/widgets/barcode_scan_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'm19_device_support.dart';

const _denied =
    "Couldn't open your camera — allow camera access in Settings, then try "
    'again.';
const _prompt = 'Point camera at a food barcode';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('M19 D1 / D9 / D11: the barcode camera on the device',
      (t) async {
    final reported = <AppFailure>[];
    setFailureSink((f) {
      reported.add(f);
      mark('REPORTED ${f.origin}: ${f.error}');
    });
    addTearDown(resetFailureSink);
    final life = AppLifecycleListener(
        onStateChange: (s) => mark('LIFECYCLE ${s.name}'));
    addTearDown(life.dispose);

    await t.pumpWidget(MaterialApp(
      theme: TwelveCircleTheme.theme,
      home: Scaffold(body: BarcodeScanView(onFound: (_) => null)),
    ));

    // ── D1: the system asks; the driver taps "Don't allow". ──
    mark('DO deny');
    final denied = await waitFor(t, () => shown(_denied));
    mark('STATE d1 denied-message-shown=$denied '
        'prompt-shown=${shown(_prompt)} reported=${reported.length}');
    await ready(t, 'd1_denied');

    // ── D9 part 1 (RF1): no second dialog after Deny. ──
    mark('DO watch-no-dialog');
    final end = DateTime.now().add(const Duration(seconds: 16));
    while (DateTime.now().isBefore(end)) {
      await realWait(const Duration(milliseconds: 250));
      await t.pump();
    }
    mark('STATE d9a still-denied=${shown(_denied)} reported=${reported.length}');

    // ── D9 part 2 (R-4): Settings, grant, come back. ──
    mark('DO settings-grant-return');
    final started =
        await waitFor(t, () => shown(_prompt) && !shown(_denied));
    mark('STATE d9b camera-started-after-settings=$started '
        'denied-still-shown=${shown(_denied)} reported=${reported.length}');
    await ready(t, 'd9_after_settings');

    // ── D11: Home for 30 s with the camera running, then back. ──
    mark('DO background-30');
    // Frames stop while the app is hidden: wait on the real clock.
    await realWait(const Duration(seconds: 50));
    await waitFor(t, () => shown(_prompt) || shown(_denied),
        timeout: const Duration(seconds: 30));
    mark('STATE d11 back prompt-shown=${shown(_prompt)} '
        'denied-shown=${shown(_denied)} reported=${reported.length}');
    await ready(t, 'd11_after_background');

    mark('STATE end reported=${reported.map((f) => f.origin).toList()}');
    expect(denied, isTrue, reason: 'D1: the denied words');
    expect(started, isTrue, reason: 'D9: the camera starts after Settings');
    mark('END');
  });
}
