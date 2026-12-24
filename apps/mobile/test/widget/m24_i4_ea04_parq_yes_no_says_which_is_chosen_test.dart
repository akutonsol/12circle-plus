import 'dart:convert';
import 'dart:ui' show Tristate;

import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 24 · Item 4 · batch X1 · EA-I4-04 (REVIEW_I4_ERRORS_A11Y I4-04),
// the decision-free part: the intake's Yes/No buttons (`_YesNoBtn`: all
// eight PAR-Q questions, injuries, coached before) say they are buttons and
// which one is chosen.
//
// `_YesNoBtn` was a bare GestureDetector around a tinted box: TalkBack and
// VoiceOver read "No" and "Yes" with no button role and no selected state, so
// a blind member could not tell which PAR-Q answer was stored before going
// on. It now carries the flags the bottom bar's `_NavItem` carries (M18-A11Y:
// MergeSemantics + Semantics(button, selected)). Flags only: no new words.
//
// NOT changed (owner decision, recorded): the buttons stay 40 dp tall; the
// last control pins that.
//
// Harness: intake_step_bar_large_text_test's — the real IntakeFlowScreen
// opened on the PAR-Q page (step 2) by a fake server's onboarding_step.
// MOCKED.
// HOW TO SEE IT FAIL: intake_flow_screen.dart from
// cplus-run/mission24/impl/I4_X1/before/.

const _uid = '00000000-0000-4000-8000-0000000f1e04';
const _parqPage = 2;
const _q1 = 'Has a doctor ever told you that you have a heart condition and '
    'should only perform physical activity recommended by a doctor?';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': _uid,
        'role': 'authenticated',
        'exp': exp,
        'aud': 'authenticated'
      })}.'
      'not-verified-client-side';
}

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => jsonEncode({
        'access_token': _jwt(),
        'token_type': 'bearer',
        'expires_in': 315360000,
        'refresh_token': 'test-refresh',
        'user': {
          'id': _uid,
          'app_metadata': {},
          'user_metadata': {},
          'aud': 'authenticated',
          'created_at': '2026-01-01T00:00:00Z',
        },
      });
  @override
  Future<bool> hasAccessToken() async => true;
  @override
  Future<void> persistSession(String persistSessionString) async {}
  @override
  Future<void> removePersistedSession() async {}
}

class _MemoryStore extends GotrueAsyncStorage {
  final Map<String, String> _m = {};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

class _Server extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.contains('/auth/v1/')) {
      return _json({'error': 'offline'}, 400, request);
    }
    if (path.startsWith('/storage/')) {
      return _json({
        'statusCode': '404',
        'error': 'not_found',
        'message': 'Object not found'
      }, 400, request);
    }
    if (path == '/rest/v1/user_profiles') {
      if (request.method == 'GET') {
        final profile = {'id': _uid, 'onboarding_step': _parqPage};
        final single =
            request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
        return _json(single ? profile : [profile], 200, request);
      }
      return request.url.queryParameters.containsKey('select')
          ? _json([
              {'id': _uid}
            ], 200, request)
          : http.StreamedResponse(const Stream.empty(), 204, request: request);
    }
    return _json([], 200, request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _Server(),
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 12; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openParq(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(390, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: IntakeFlowScreen())));
    await settle(t);
    expect(find.text(_q1), findsOneWidget, reason: 'premise: the PAR-Q page');
  }

  /// Question 1's card, and its No / Yes buttons.
  Finder card() =>
      find.ancestor(of: find.text(_q1), matching: find.byType(Container)).first;
  Finder answer(String label) =>
      find.descendant(of: card(), matching: find.text(label));

  SemanticsNode node(WidgetTester t, String label) =>
      t.getSemantics(answer(label));

  testWidgets(
      'THE defect: each answer is announced as a button that says whether it '
      'is the chosen one', (t) async {
    final handle = t.ensureSemantics();
    await openParq(t);
    final no = node(t, 'No');
    final yes = node(t, 'Yes');
    expect(no.label, 'No');
    expect(yes.label, 'Yes');
    expect(no.id, isNot(yes.id), reason: 'two answers, two nodes');
    for (final n in [no, yes]) {
      expect(n.flagsCollection.isButton, isTrue,
          reason: 'THE defect: "${n.label}" had no button role');
      expect(n.getSemanticsData().hasAction(SemanticsAction.tap), isTrue,
          reason: '"${n.label}" can be pressed from the tree');
    }
    // Unanswered is stored as No (initState), and that is what is said.
    expect(no.flagsCollection.isSelected, Tristate.isTrue,
        reason: 'THE defect: the stored answer was not announced as chosen');
    expect(yes.flagsCollection.isSelected, Tristate.isFalse);
    handle.dispose();
  });

  testWidgets(
      'choosing Yes from the tree moves "selected" to Yes, and back to No',
      (t) async {
    final handle = t.ensureSemantics();
    await openParq(t);
    void press(String label) {
      final n = node(t, label);
      n.owner!.performAction(n.id, SemanticsAction.tap);
    }

    press('Yes');
    await t.pump(const Duration(milliseconds: 300));
    expect(node(t, 'Yes').flagsCollection.isSelected, Tristate.isTrue);
    expect(node(t, 'No').flagsCollection.isSelected, Tristate.isFalse);
    // The page says so too: Yes on any question raises the physician notice.
    expect(
        find.text(
            'Please consult your physician before starting an exercise program.'),
        findsOneWidget);
    press('No');
    await t.pump(const Duration(milliseconds: 300));
    expect(node(t, 'No').flagsCollection.isSelected, Tristate.isTrue);
    expect(node(t, 'Yes').flagsCollection.isSelected, Tristate.isFalse);
    handle.dispose();
  });

  testWidgets(
      'control: a tap still chooses; the buttons are still 40 dp tall (the '
      '40 → 44 height is an owner decision, not made here)', (t) async {
    await openParq(t);
    expect(t.getSize(answer('No')).height, lessThan(40));
    for (final label in ['No', 'Yes']) {
      final box = find
          .ancestor(of: answer(label), matching: find.byType(AnimatedContainer))
          .first;
      expect(t.getSize(box).height, 40, reason: label);
    }
    await t.tap(answer('Yes'));
    await t.pump(const Duration(milliseconds: 300));
    expect(
        find.text(
            'Please consult your physician before starting an exercise program.'),
        findsOneWidget);
  });
}
