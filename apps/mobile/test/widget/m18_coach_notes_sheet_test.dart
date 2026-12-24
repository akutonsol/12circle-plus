// Mission 18 · the coach's private notes sheet (coach workflows sweep).
//
// CW-4 · the Send control was a bare GestureDetector round an icon: no
// label, no button, so VoiceOver / TalkBack had nothing to announce or
// activate and a coach using a screen reader could not add a note. Neither
// naming guard saw it (one looks at IconButton only, the other's window ends
// before the icon). The app's own word for every other send control is
// "Send" (OD-M17-17 items 31 and 41).
//
// CW-2 · each note was dated `createdAt.month/day/year` of the parsed
// `timestamptz`, which is the UTC date: a note written at 21:30 in New York
// was dated the next day.
//
// Harness: coach_notes_report_failures_test.dart's, copied unchanged (the
// real sheet and the real service against a fake PostgREST).
//
// HOW TO SEE IT FAIL: run against cb3b883's coach_notes_sheet.dart: no
// semantics node is labelled "Send"; in a zone behind UTC (the host's
// America/Jamaica, or TZ=America/New_York) the note shows the next day.
import 'dart:convert';
import 'dart:io' as io;

import 'package:circle_fitness/features/coach_notes/presentation/coach_notes_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

const _uid = '00000000-0000-4000-8000-0000000c0ac4';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

/// The token is read, never verified client-side.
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

/// `coach_notes`, which can be told to fail its read or its insert.
class _Server extends http.BaseClient {
  bool readFails = false;
  bool insertFails = false;
  final notes = <Map<String, Object?>>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (!request.url.path.endsWith('/coach_notes')) {
      return _json([], 200, request);
    }
    if (request.method == 'GET') {
      if (readFails) return _json({'message': 'offline'}, 500, request);
      return _json(notes, 200, request);
    }
    if (request.method == 'POST') {
      if (insertFails) return _json({'message': 'offline'}, 500, request);
      final row =
          jsonDecode((request as http.Request).body) as Map<String, dynamic>;
      notes.insert(0, {
        ...row,
        'id': 'n${notes.length + 1}',
        'created_at': '2026-11-12T10:00:00Z',
      });
      return _json(null, 201, request);
    }
    return _json([], 200, request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  late _Server server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  setUp(() {
    server
      ..readFails = false
      ..insertFails = false
      ..notes.clear();
  });

  /// Opens the sheet for client X, as client detail's Notes action does.
  Future<void> openSheet(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(500, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) => TextButton(
              onPressed: () =>
                  showCoachNotesSheet(context, ref, 'client-x', 'Ana Lee'),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  String mdy(DateTime d) => '${d.month}/${d.day}/${d.year}';

  group('CW-4 · Send is a named button', () {
    testWidgets('a screen reader finds a "Send" button it can press',
        (tester) async {
      final handle = tester.ensureSemantics();
      await openSheet(tester);
      expect(
          tester.getSemantics(find.bySemanticsLabel('Send')),
          matchesSemantics(
              label: 'Send',
              isButton: true,
              hasEnabledState: true,
              isEnabled: true,
              hasTapAction: true),
          reason: 'THE defect: the control had no name and no button role');
      handle.dispose();
    });

    testWidgets('pressing it through semantics saves the note', (tester) async {
      final handle = tester.ensureSemantics();
      await openSheet(tester);
      await tester.enterText(find.byType(TextField), 'Prefers mornings');
      tester.semantics.tap(find.semantics.byLabel('Send'));
      await tester.pumpAndSettle();
      expect(server.notes.single['body'], 'Prefers mornings');
      handle.dispose();
    });
  });

  group('CW-2 · a note is dated on the coach\'s own day', () {
    testWidgets('an evening note shows its own day, not UTC\'s',
        (tester) async {
      final evening = DateTime(2026, 3, 5, 21, 30);
      server.notes.add({
        'id': 'n1',
        'client_id': 'client-x',
        'coach_id': _uid,
        'body': 'Left knee',
        'tag': 'injury',
        'created_at': evening.toUtc().toIso8601String(),
      });
      await openSheet(tester);
      expect(find.textContaining(mdy(evening)), findsOneWidget,
          reason: 'THE defect: the note showed the UTC date');
      final utc = evening.toUtc();
      if (mdy(utc) != mdy(evening)) {
        expect(find.textContaining(mdy(utc)), findsNothing);
      }
    });

    test('premise: in this zone the case above can fail on the old code', () {
      final evening = DateTime(2026, 3, 5, 21, 30);
      if (mdy(evening.toUtc()) == mdy(evening)) {
        markTestSkipped('this zone (${evening.timeZoneName}) is not behind '
            'UTC at 21:30, so the UTC and local days agree: the dated case '
            'passes on the old code too. Run with TZ=America/New_York.');
      }
    });

    // M18 · FT-3: the dated case discriminates only in a zone behind UTC, so
    // this guard holds the fix in every zone (CI runs in UTC).
    test('source: the note date is formatted from the local instant', () {
      final src = io.File(
              'lib/features/coach_notes/presentation/coach_notes_sheet.dart')
          .readAsStringSync();
      final calls =
          RegExp(r'_mdy\((?!DateTime )([^)]*\)?)\)').allMatches(src).toList();
      expect(calls, isNotEmpty);
      for (final c in calls) {
        expect(c.group(1), endsWith('.toLocal()'),
            reason: 'every _mdy( argument is local: ${c.group(0)}');
      }
    });
  });
}
