// Mission 23 · P3 · C-12 (category-1 part) · the private-note delete control.
//
// coach_notes_sheet.dart drew each note's delete as a bare GestureDetector
// round a 16 dp `Icons.close`: no label and no button, so VoiceOver / TalkBack
// had nothing to announce or press, and the target was 16 x 16 dp. It is now
// one button named "Delete note", with a 44 dp target (the M18 · CW-4 pattern
// of the same sheet's Send). Confirmation or undo is NOT added: that is a new
// control, an owner decision (M21 C-12, part 2).
//
// Harness: coach_note_delete_reports_failure_test.dart's, copied unchanged
// (the real sheet and the real service against a fake PostgREST). MOCKED.
// HOW TO SEE IT FAIL: the worktree's coach_notes_sheet.dart at cb3b883 + the
// M15-M22 working tree (logs/C-12_before.log).
import 'dart:convert';
import 'dart:ui' show SemanticsAction;

import 'package:circle_fitness/features/coach_notes/presentation/coach_notes_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

const _uid = '00000000-0000-4000-8000-0000000c0c12';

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

/// `coach_notes`: read, insert and delete.
class _Server extends http.BaseClient {
  final notes = <Map<String, Object?>>[];
  int deletes = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (!request.url.path.endsWith('/coach_notes')) {
      return _json([], 200, request);
    }
    if (request.method == 'GET') return _json(notes, 200, request);
    if (request.method == 'POST') {
      final row =
          jsonDecode((request as http.Request).body) as Map<String, dynamic>;
      notes.insert(0, {
        ...row,
        'id': 'n${notes.length + 1}',
        'created_at': '2026-11-12T10:00:00Z',
      });
      return _json(null, 201, request);
    }
    if (request.method == 'DELETE') {
      deletes++;
      // M26 · FOLLOW2: as PostgREST answers: the removed rows when they are
      // asked for (`select=`), else 204.
      final removed = [
        for (final n in notes) {'id': n['id']}
      ];
      notes.clear();
      return request.url.queryParameters.containsKey('select')
          ? _json(removed, 200, request)
          : _json(null, 204, request);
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
      ..notes.clear()
      ..deletes = 0;
  });

  Future<void> openWithANote(WidgetTester tester) async {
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
    await tester.enterText(find.byType(TextField), 'Watch left knee');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(find.text('Watch left knee'), findsOneWidget, reason: 'premise');
  }

  testWidgets('the delete cross is one button a screen reader names',
      (tester) async {
    final handle = tester.ensureSemantics();
    await openWithANote(tester);
    expect(find.bySemanticsLabel('Delete note'), findsOneWidget,
        reason: 'THE defect: the cross had no name at all');
    expect(
        tester.getSemantics(find.bySemanticsLabel('Delete note')),
        matchesSemantics(
            label: 'Delete note', isButton: true, hasTapAction: true));
    handle.dispose();
  });

  testWidgets('pressed through the screen reader, it deletes the note',
      (tester) async {
    final handle = tester.ensureSemantics();
    await openWithANote(tester);
    final node = tester.getSemantics(find.bySemanticsLabel('Delete note'));
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await tester.pumpAndSettle();
    expect(server.deletes, 1);
    expect(find.text('Watch left knee'), findsNothing);
    handle.dispose();
  });

  testWidgets('its target is at least 44 x 44 dp', (tester) async {
    await openWithANote(tester);
    final target = find
        .ancestor(
            of: find.byIcon(Icons.close),
            matching: find.byType(GestureDetector))
        .first;
    final size = tester.getSize(target);
    expect(size.width, greaterThanOrEqualTo(44),
        reason: 'THE defect: a 16 dp target');
    expect(size.height, greaterThanOrEqualTo(44));
    // A tap anywhere in it — here its bottom-left corner, off the drawn
    // cross — deletes.
    final r = tester.getRect(target);
    await tester.tapAt(r.bottomLeft + const Offset(3, -3));
    await tester.pumpAndSettle();
    expect(server.deletes, 1);
  });

  testWidgets('control: the cross is still drawn, and a tap on it deletes',
      (tester) async {
    await openWithANote(tester);
    expect(find.byIcon(Icons.close), findsOneWidget);
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(server.deletes, 1);
    expect(find.text('Watch left knee'), findsNothing);
  });
}
