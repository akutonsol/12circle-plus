// OD-24 · the minimum-app-build gate, app side (server: migration 221).
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:circle_fitness/core/config/app_build.dart';

void main() {
  setUp(() => appUpdateRequired.value = false);

  test('the build the app reports is pubspec.yaml\'s build number', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final m = RegExp(r'^version:\s*[^+\s]+\+(\d+)', multiLine: true).firstMatch(pubspec);
    expect(m, isNotNull, reason: 'pubspec.yaml has no +build number');
    expect(kAppBuild, int.parse(m!.group(1)!));
  });

  test('every request carries x-app-build with that build', () {
    expect(appBuildHeaders, {'x-app-build': '$kAppBuild'});
  });

  test('only the server\'s PT426 means "update required"', () {
    expect(isAppUpdateRequired(const PostgrestException(message: 'app_update_required', code: 'PT426')), isTrue);
    expect(isAppUpdateRequired(const PostgrestException(message: 'nope', code: '42501')), isFalse);
    expect(isAppUpdateRequired(StateError('PT426')), isFalse);
    expect(isAppUpdateRequired(null), isFalse);
  });

  test('a refused award raises the gate; any other failure does not', () {
    expect(noteAppUpdateRequired(const PostgrestException(message: 'x', code: '22023')), isFalse);
    expect(appUpdateRequired.value, isFalse);
    expect(noteAppUpdateRequired(const PostgrestException(message: 'x', code: 'PT426')), isTrue);
    expect(appUpdateRequired.value, isTrue);
  });

  test('the policy read raises the gate only when the server says unsupported', () {
    applyAppVersionPolicy([
      {'enforced': false, 'min_supported_build': null, 'your_build': kAppBuild, 'supported': true}
    ]);
    expect(appUpdateRequired.value, isFalse);
    applyAppVersionPolicy([]); // a database without 221 / no row
    applyAppVersionPolicy(null);
    expect(appUpdateRequired.value, isFalse);
    applyAppVersionPolicy([
      {'enforced': true, 'min_supported_build': 9, 'your_build': 1, 'supported': false}
    ]);
    expect(appUpdateRequired.value, isTrue);
  });

  testWidgets('the gate shows the app until refused, then the update screen over it', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: AppUpdateGate(child: Text('the app'))));
    expect(find.text('the app'), findsOneWidget);
    expect(find.text('Update required'), findsNothing);
    appUpdateRequired.value = true;
    await tester.pump();
    expect(find.text('Update required'), findsOneWidget);
  });
}
