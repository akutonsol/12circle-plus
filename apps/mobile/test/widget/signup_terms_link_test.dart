// J1 · the sign-up screen's Terms of Service (P5 app-journey audit).
//
// "I agree to the Terms of Service" asked a new member to agree to a document
// the screen gave no way to read: "Terms of Service" was plain text that only
// ticked the box, and /terms-of-service sits behind sign-in. The tick and its
// label were also one unlabelled gesture, so a screen reader announced
// neither a checkbox nor its state. The box and "I agree to the" now tick the
// agreement (a checkbox, with its state); "Terms of Service" opens the terms.
import 'package:circle_fitness/features/auth/presentation/signup_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _MemoryStore extends GotrueAsyncStorage {
  final Map<String, String> _m = {};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> setItem({required String key, required String value}) async => _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  Future<void> open(WidgetTester t, {double width = 900}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = Size(width, 2400);
    addTearDown(t.view.reset);
    final router = GoRouter(initialLocation: '/signup', routes: [
      GoRoute(path: '/signup', builder: (_, __) => const SignupScreen()),
      GoRoute(path: '/login', builder: (_, __) => const Scaffold(body: Text('SIGN IN'))),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(child: MaterialApp.router(routerConfig: router)));
    await t.pumpAndSettle();
  }

  testWidgets('"Terms of Service" opens the terms, signed out, and Back returns to the form',
      (t) async {
    await open(t);
    expect(Supabase.instance.client.auth.currentSession, isNull, reason: 'premise: signed out');
    await t.enterText(find.byType(TextField).at(0), 'New');
    await t.ensureVisible(find.text('Terms of Service'));
    await t.tap(find.text('Terms of Service'));
    await t.pumpAndSettle();
    expect(find.text('TERMS OF SERVICE'), findsOneWidget,
        reason: 'THE defect: the terms could not be opened from sign-up');

    await t.tap(find.byTooltip('Back'));
    await t.pumpAndSettle();
    expect(find.text('Create Account'), findsOneWidget);
    expect(find.text('New'), findsOneWidget, reason: 'what was typed is kept');
  });

  testWidgets('opening the terms does not tick the agreement', (t) async {
    final h = t.ensureSemantics();
    await open(t);
    final box = find.bySemanticsLabel('I agree to the Terms of Service');
    await t.ensureVisible(find.text('Terms of Service'));
    await t.tap(find.text('Terms of Service'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Back'));
    await t.pumpAndSettle();
    expect(t.getSemantics(box), isSemantics(hasCheckedState: true, isChecked: false));
    h.dispose();
  });

  testWidgets('the agreement is a checkbox that says whether it is ticked', (t) async {
    final h = t.ensureSemantics();
    await open(t);
    final box = find.bySemanticsLabel('I agree to the Terms of Service');
    expect(box, findsOneWidget, reason: 'THE defect: the tick had no name');
    expect(t.getSemantics(box), isSemantics(hasCheckedState: true, isChecked: false));
    await t.ensureVisible(find.text('I agree to the '));
    await t.tap(find.text('I agree to the '));
    await t.pump();
    expect(t.getSemantics(box), isSemantics(hasCheckedState: true, isChecked: true));
    final link = find.bySemanticsLabel('Terms of Service');
    expect(t.getSemantics(link), isSemantics(isLink: true));
    h.dispose();
  });

  testWidgets('control: without the tick, Create Account still refuses', (t) async {
    await open(t);
    final fields = find.byType(TextField);
    await t.enterText(fields.at(0), 'New');
    await t.enterText(fields.at(1), 'Member');
    await t.enterText(fields.at(2), 'new@member.test');
    await t.enterText(fields.at(3), 'longenough1');
    await t.ensureVisible(find.text('Create Account'));
    await t.tap(find.text('Create Account'));
    await t.pump();
    expect(find.text('Please agree to the Terms of Service'), findsOneWidget);
  });

  testWidgets('the row fits a 320 dp phone', (t) async {
    await open(t, width: 320);
    expect(t.takeException(), isNull);
    expect(find.text('Terms of Service'), findsOneWidget);
  });
}
