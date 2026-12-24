import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/account_app.dart';

// Mission 23 · P3 · G-10 (category-1 part): the sign-in fields offered no
// autofill — AuthField had no `autofillHints` and nothing in lib used an
// AutofillGroup, so a password manager could not fill the email and password.
// Fixed: an optional `autofillHints` on AuthField; Sign In passes
// AutofillHints.email / AutofillHints.password, inside one AutofillGroup.
//
// NOT IN SCOPE, AND PINNED AS UNCHANGED: `newPassword` on Create Account and
// the reset screen. It changes the iOS UI (strong-password sheet) and depends
// on associated domains, so it waits for an iOS device check (category 3).
//
// Harness: the real app root, router and screens, signed out, on the fake
// server (support/account_app.dart), as m18_auth_screen_reader_test. MOCKED.
// HOW TO SEE IT FAIL: auth_design.dart and login_screen.dart from
// cplus-run/mission23/p3_impl/AD/before/ (logs/G-10_before.wt.log).

final _server = AccountServer();
final _realtime = FakeRealtime();

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) => Completer<Object?>().future);
    await initAccountSupabase(_server, _realtime, MemoryStore());
  });

  setUp(() {
    _server.reset();
    setFailureSink((_) {});
    addTearDown(resetFailureSink);
  });

  Future<void> open(WidgetTester t, String at) async {
    await mountApp(t, as: null);
    t.view
      ..physicalSize = const Size(390, 2400)
      ..devicePixelRatio = 1;
    appRouter(t).go(at);
    await settleApp(t, 20);
    expect(appPath(t), at, reason: 'premise: on $at');
  }

  List<TextField> fields(WidgetTester t) =>
      t.widgetList<TextField>(find.byType(TextField)).toList();

  testWidgets(
      'Sign In: the email and password fields carry their autofill hints, '
      'in one AutofillGroup', (t) async {
    await open(t, '/login');
    final f = fields(t);
    expect(f, hasLength(2), reason: 'premise: email and password');
    expect(f[0].autofillHints, [AutofillHints.email],
        reason: 'THE defect: the email field offered no autofill');
    expect(f[1].autofillHints, [AutofillHints.password],
        reason: 'THE defect: the password field offered no autofill');
    for (final field in find.byType(TextField).evaluate()) {
      expect(
          find.ancestor(
              of: find.byWidget(field.widget),
              matching: find.byType(AutofillGroup)),
          findsOneWidget,
          reason: 'THE defect: the two fields are not one autofill context');
    }
    await unmountApp(t, _server);
  });

  // M23 review FIX_REVIEW_P3_AD F-1: the group committed (asked the platform
  // to SAVE the credentials) whenever it was disposed, so leaving after a
  // failed or abandoned sign-in could offer to save a wrong password. It now
  // cancels on dispose; only a successful sign-in commits.
  testWidgets(
      'Sign In: leaving without signing in does not ask to save the '
      'credentials', (t) async {
    await open(t, '/login');
    final f = find.byType(TextField);
    await t.enterText(f.at(0), 'someone@example.com');
    await t.enterText(f.at(1), 'not-their-password');
    await settleApp(t, 5);
    t.testTextInput.log.clear();
    appRouter(t).go('/signup'); // as the "Create an account" link does
    await settleApp(t, 20);
    expect(appPath(t), '/signup', reason: 'premise: left Sign In');
    final saves = t.testTextInput.log.where((c) =>
        c.method == 'TextInput.finishAutofillContext' && c.arguments == true);
    expect(saves, isEmpty,
        reason: 'leaving Sign In asked the platform to save the credentials');
    await unmountApp(t, _server);
  });

  testWidgets(
      'control: Create Account and Forgot Password are unchanged — no '
      'autofill hints (newPassword waits for an iOS device check)', (t) async {
    for (final at in ['/signup', '/forgot-password']) {
      await open(t, at);
      final f = fields(t);
      expect(f, isNotEmpty, reason: 'premise: $at has fields');
      for (final field in f) {
        expect(field.autofillHints, isEmpty,
            reason: '$at is not in scope (TextField default)');
      }
      expect(find.byType(AutofillGroup), findsNothing);
      await unmountApp(t, _server);
    }
  });
}
