import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/package_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 24 · Item 4 · batch X1 · EA-I4-03 (REVIEW_I4_ERRORS_A11Y I4-03):
// the coach's PAR-Q answers are named to a screen reader.
//
// On a client's PAR-Q tab each answered question is drawn as a coloured
// circle holding an icon (warning = the client answered Yes, check = No),
// then the question. The icon had no semanticLabel, so VoiceOver/TalkBack
// read the eight questions and never the answers: the per-question medical
// answer was carried by icon and colour only.
//
// Each answered question is now one node, read on its own: the question is
// its label and the answer its value (X1-R1, REVIEW_I4_X1 — the first fix
// named the icon, which ran every answer into one card-long label). The
// answers use the member-side words for them,
// 'Yes' and 'No' — the labels of the intake PAR-Q buttons
// (intake_flow_screen.dart, `_YesNoBtn(label: 'No'` / `label: 'Yes'`). No new
// wording: the last test checks those literals are still there, byte for
// byte.
//
// Harness: coach_reads_assessment_through_logged_route_test's — the real
// ClientDetailScreen, the assessment read through the real RPC against a
// fake server. MOCKED.
// HOW TO SEE IT FAIL: client_detail_screen.dart from
// cplus-run/mission24/impl/I4_X1/before/ (no answer at all) or
// cplus-run/mission24/impl/I4_X3/before/ (answers in one card-long label).

const _uid = '00000000-0000-4000-8000-0000000c0a37';
const _clientId = '00000000-0000-4000-8000-00000000c137';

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

/// Questions 1 and 3 answered Yes, 2 and 4 answered No; 5–8 not answered.
const _fourAnswers = {'1': true, '2': false, '3': true, '4': false};

/// What the server answers; [_fourAnswers] unless a test says otherwise.
var _answers = <String, bool>{..._fourAnswers};

class _Server extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.startsWith('/storage/')) {
      return _json(request, 400, {
        'statusCode': '404',
        'error': 'not_found',
        'message': 'Object not found'
      });
    }
    if (path.endsWith('/rpc/get_client_assessment')) {
      return _json(request, 200, [
        {
          'client_id': _clientId,
          'has_assessment': true,
          'onboarding_complete': true,
          'first_name': 'Jordan',
          'last_name': 'Test',
          'risk_level': 'high',
          'risk_score': 2,
          'risk_flags': '',
          'parq_answers': _answers,
          'medical_conditions': '',
          'has_injuries': false,
        }
      ]);
    }
    if (request.method != 'GET') return _json(request, 201, []);
    final table = path.split('/').last;
    final wantsObject =
        request.headers['Accept']?.contains('vnd.pgrst.object') ?? false;
    final row = table == 'user_profiles'
        ? {
            'id': _clientId,
            'first_name': 'Jordan',
            'last_name': 'Test',
            'coaching_mode': 'coached',
            'created_at': '2026-01-02T10:00:00Z',
            'onboarding_complete': true,
            'role': 'client',
          }
        : null;
    if (wantsObject) {
      return row == null
          ? _json(request, 406, {
              'code': 'PGRST116',
              'message':
                  'JSON object requested, multiple (or no) rows returned',
              'details': 'The result contains 0 rows',
              'hint': null,
            })
          : _json(request, 200, row);
    }
    return _json(request, 200, [if (row != null) row]);
  }

  http.StreamedResponse _json(
          http.BaseRequest request, int status, Object? body) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: request, headers: {'content-type': 'application/json'});
}

/// Client detail runs repeating animations, so `pumpAndSettle` would not return.
Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 20; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _io(WidgetTester t) async {
  for (var i = 0; i < 3; i++) {
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await _settle(t);
  }
}

Future<void> _openParq(WidgetTester t) async {
  t.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(1200, 4000);
  addTearDown(t.view.reset);
  await t.pumpWidget(ProviderScope(
    overrides: [
      clientHasPaidPlanProvider(_clientId).overrideWith((ref) async => false),
      clientScheduleProvider(_clientId).overrideWith((ref) async => null),
      clientScoreProvider(_clientId).overrideWith((ref) async => null),
      myProgramsProvider
          .overrideWith((ref) async => const <Map<String, dynamic>>[]),
    ],
    child: const MaterialApp(
      home: ClientDetailScreen(
          clientId: _clientId, clientName: 'Jordan', owner: _uid),
    ),
  ));
  await _io(t);
  await t.tap(find.widgetWithText(Tab, 'PAR-Q'));
  await _settle(t);
  expect(find.text('PAR-Q SCREENING'), findsOneWidget, reason: 'premise');
}

/// The answer icon on [question]'s row.
Finder _iconOf(String question) => find.descendant(
    of: find
        .ancestor(of: find.text(question), matching: find.byType(Row))
        .first,
    matching: find.byType(Icon));

const _yes = [
  'Heart condition diagnosed by a doctor?',
  'Chest pain in the past month (at rest)?',
];
const _no = [
  'Chest pain during physical activity?',
  'Dizziness or fainting spells?',
];

void main() {
  final reported = <String>[];

  setUpAll(() async {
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

  setUp(() {
    _answers = {..._fourAnswers};
    reported.clear();
    setFailureSink((f) => reported.add(f.origin));
  });
  tearDown(resetFailureSink);

  testWidgets(
      'THE defect: each answered PAR-Q question\'s answer is announced — '
      'Yes or No, not only drawn as an icon and a colour', (t) async {
    final handle = t.ensureSemantics();
    await _openParq(t);
    for (final q in _yes) {
      expect(t.widget<Icon>(_iconOf(q)).icon, Icons.warning_amber_rounded,
          reason: 'premise: $q was answered Yes');
    }
    for (final q in _no) {
      expect(t.widget<Icon>(_iconOf(q)).icon, Icons.check,
          reason: 'premise: $q was answered No');
    }
    // One node per answered question: the question is its label, the answer
    // its value — read together, and never run into the other rows.
    for (final (qs, answer) in [(_yes, 'Yes'), (_no, 'No')]) {
      for (final q in qs) {
        final node = t.getSemantics(find.text(q));
        expect(node.label, q,
            reason: 'THE defect: "$q" was not its own node (read: '
                '"${node.label}")');
        expect(node.value, answer,
            reason: 'THE defect: the answer to "$q" was never announced');
      }
    }
    final nodes = {
      for (final q in [..._yes, ..._no]) t.getSemantics(find.text(q)).id
    };
    expect(nodes, hasLength(4),
        reason: 'one node per answered question, nothing else');
    handle.dispose();
  });

  testWidgets(
      'X3b · F5: ONE answered question (a partial PAR-Q) is still its own '
      'node — question and answer, not run into the card\'s heading',
      (t) async {
    _answers = {'1': true};
    final handle = t.ensureSemantics();
    await _openParq(t);
    final q = _yes.first;
    expect(find.text(_yes.last), findsNothing, reason: 'premise: one answer');
    expect(t.widget<Icon>(_iconOf(q)).icon, Icons.warning_amber_rounded,
        reason: 'premise: answered Yes');
    final node = t.getSemantics(find.text(q));
    expect(node.label, q,
        reason: 'the row merged into another node (read: "${node.label}")');
    expect(node.value, 'Yes');
    expect(t.getSemantics(find.text('PAR-Q SCREENING')).id, isNot(node.id),
        reason: 'the heading is not part of the answer\'s node');
    handle.dispose();
  });

  testWidgets(
      'control: unanswered questions draw nothing and announce nothing; the '
      'visual is unchanged (icon, colour, 14 px in a 24 px circle)', (t) async {
    final handle = t.ensureSemantics();
    await _openParq(t);
    expect(find.text('Bone or joint problem that exercise may worsen?'),
        findsNothing);
    final yes = t.widget<Icon>(_iconOf(_yes.first));
    expect(yes.size, 14);
    expect(yes.color, const Color(0xFFFFB4AB));
    final no = t.widget<Icon>(_iconOf(_no.first));
    expect(no.size, 14);
    expect(no.color, const Color(0xFF4ADE80));
    // The icon box is held to its 24 px circle (a 14 px glyph inside).
    expect(t.getSize(_iconOf(_yes.first)), const Size(24, 24));
    expect(t.getSize(_iconOf(_no.first)), const Size(24, 24));
    handle.dispose();
  });

  test(
      'the words are the intake PAR-Q\'s own, byte for byte: '
      "_YesNoBtn(label: 'No' … label: 'Yes')", () {
    final intake =
        File('lib/features/onboarding/presentation/intake_flow_screen.dart')
            .readAsStringSync();
    expect(intake, contains("_YesNoBtn(label: 'No', selected: !yes,"));
    expect(intake, contains("_YesNoBtn(label: 'Yes', selected: yes,"));
    final detail =
        File('lib/features/dashboard/presentation/client_detail_screen.dart')
            .readAsStringSync();
    expect(detail, contains("value: answered ? 'Yes' : 'No',"));
  });
}
