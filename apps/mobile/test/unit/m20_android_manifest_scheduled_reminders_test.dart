import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// M20 · D3 (found on the emulator in the M19 device run). A habit reminder is
// scheduled with flutter_local_notifications' zonedSchedule
// (habit_reminder_service.dart). On Android the plugin shows a scheduled
// notification from its ScheduledNotificationReceiver, and its README
// (v18.0.1, the version in pubspec.lock) requires the app to declare that
// receiver (and the boot receiver
// that re-arms reminders after a restart). The plugin's own manifest declares
// neither. This app never declared them (since the first commit), so on the
// emulator the alarm fired at the right local time ("1 wakes", target
// .../ScheduledNotificationReceiver) and no notification was ever posted,
// with no error from the app.
//
// This test reads the manifest the app ships. A device run (D3 in
// MISSION20_DEVICE_VERIFICATION_D1-D11.md) is the proof that the
// notification appears.
//
// HOW TO SEE IT FAIL: restore android/app/src/main/AndroidManifest.xml from
// cplus-run/mission20/before_copies/.

const _pkg = 'com.dexterous.flutterlocalnotifications';

String _read(String path) => File(path).readAsStringSync();

/// The `<receiver …>…</receiver>` (or self-closing) element named [name].
String? _receiver(String manifest, String name) {
  final m = RegExp(
    r'<receiver\b[^>]*android:name="' +
        RegExp.escape(name) +
        r'"[^>]*?(/>|>[\s\S]*?</receiver>)',
  ).firstMatch(manifest);
  return m?.group(0);
}

void main() {
  // Comments removed first: a receiver inside <!-- --> is not declared.
  final manifest = _read('android/app/src/main/AndroidManifest.xml')
      .replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');

  test('the app schedules reminders with zonedSchedule (the premise)', () {
    expect(
      _read('lib/features/habits/data/habit_reminder_service.dart'),
      contains('zonedSchedule('),
    );
  });

  test('ScheduledNotificationReceiver is declared, not exported', () {
    final r = _receiver(manifest, '$_pkg.ScheduledNotificationReceiver');
    expect(r, isNotNull,
        reason: 'THE defect: without it the alarm fires but no scheduled '
            'notification is ever shown on Android');
    expect(r, contains('android:exported="false"'));
  });

  test('ScheduledNotificationBootReceiver re-arms reminders after a restart',
      () {
    final r = _receiver(manifest, '$_pkg.ScheduledNotificationBootReceiver');
    expect(r, isNotNull,
        reason: 'the plugin README requires it; it re-arms the cached '
            'reminders after a restart or an app update (an intended change '
            'in M20: before, nothing was re-armed until the app was opened)');
    expect(r, contains('android:exported="false"'));
    for (final action in [
      'android.intent.action.BOOT_COMPLETED',
      'android.intent.action.MY_PACKAGE_REPLACED',
    ]) {
      expect(r, contains('android:name="$action"'), reason: action);
    }
    expect(manifest, contains('android.permission.RECEIVE_BOOT_COMPLETED'),
        reason: 'the boot receiver needs the permission (already declared)');
  });

  test('the receivers sit inside <application>', () {
    final app = RegExp(r'<application\b[\s\S]*?</application>')
        .firstMatch(manifest)
        ?.group(0);
    expect(app, isNotNull);
    expect(app, contains('$_pkg.ScheduledNotificationReceiver'));
    expect(app, contains('$_pkg.ScheduledNotificationBootReceiver'));
  });
}
